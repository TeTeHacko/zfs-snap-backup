#!/bin/bash
# Copyright (C) 2018 by Tomas Herceg <tth@rfa.cz>
# Released under GNU GPL 3 or later

# we need this hack to properly handle spaces and symlinks.
SCRIPTPATH="$( cd "$(dirname "$0")" ; pwd -P )"
source $SCRIPTPATH/shared.sh

if ! mountpoint -q $MOUNT_DIR; then
	debug "$POOL is not mounted"
	exit 1
fi

for host in ${HOSTS[@]}; do
	lockfile -r 0 $LOCK_DIR/$host || { error "lock exists" "${host}: skipping (another backup running?)"; continue; }
	options=""
	debug "backuping host" "${White}${host}"
	/sbin/zfs create -p $POOL/$host 2> >(while read line; do echo -e "${Red}${line}${Reset}" >&2; done)
	if ! mountpoint -q $MOUNT_DIR/$host; then
		# Not `return`: at top level of a script that only prints an error and
		# the loop goes on into rsync, which then writes the host into the
		# parent dataset - later hidden under the mountpoint. ~1.2 TB of such
		# copies found on big.grg 2026-10-04: the pool root was mounted while
		# the host's encrypted dataset was still waiting for its key.
		error "$POOL/$host is not mounted" "${host}: skipping"
		rm -f $LOCK_DIR/$host
		continue
	fi

	# stderr and exit codes of this run, kept until the next run of the host
	hostlog=$LOG_DIR/$host.log
	echo "`date` backup of $host" > $hostlog

	[ -r ${EXCLUDE_DIR}/${host} ] && options="$options --exclude-from ${EXCLUDE_DIR}/${host}"
	[ $DEBUG_RSYNC == 1 ] && options="$options -vP --human-readable"
	i=0
	status=255
	while [ $status -ne 0 -a $i -lt $MAX_RETRIES ]; do
		i=$(($i+1))
		debug "rsync loop try" "$i"
		rsync_command="rsync -aAX $options --bwlimit $BW_LIMIT --numeric-ids --exclude-from $EXCLUDE_PATH --delete --delete-after --ignore-errors --hard-links --inplace --delete-excluded $host:/ $MOUNT_DIR/$host"
		debug "rsync command" "$rsync_command"
		$rsync_command 2> >(tee -a $hostlog | while read line; do echo -e "${Red}${line}${Reset}" >&2; done)
		status=$?
		echo "`date` try $i: rsync exit $status" >> $hostlog
		debug "rsync status" "$status"
	done
	debug "rsync loop end" "$i $status"
	# Exit 24 = "partial transfer due to vanished source files": everything else
	# was copied, only files that disappeared while rsync ran (logs, caches, temp
	# files of a live host) were missing. A retry that comes out clean (0) is
	# still preferred, hence 24 keeps the loop going; but when the last try also
	# ends with 24 the copy is good enough to snapshot - skipping it cost a whole
	# day of backups of a host whose files simply never stop vanishing.
	#
	# 24 does not hide a real error. rsync (cleanup.c, _exit_cleanup) sets the
	# code from the io_error flags in the order DEL_LIMIT, VANISHED and, last,
	# GENERAL or an error of a single file transfer (got_xfer_error) -> 23, so
	# 23 overrides 24 whenever both happened in one run, and
	# check_vanished_status() enforces it once more. Errors that end the run
	# early (12, 30, 255, ...) are returned as they are and never become 24.
	# Only 0 and 24 get a snapshot; every other code still does not.
	snapshot=no
	if [ $status -eq 0 ] || [ $status -eq 24 ]; then
		snapshot=yes
	fi
	if [ $snapshot == yes ]; then
		if [ $status -eq 24 ]; then
			debug "rsync status 24" "${host}: only vanished files, creating snapshot anyway"
		fi
		snap_command="/sbin/zfs snap ${POOL}/${host}@$(date +'%Y-%m-%d-%H:%M:%S')"
		debug "creating snapshot" "$snap_command"
		$snap_command 2> >(while read line; do echo -e "${Red}${line}${Reset}" >&2; done)
		touch $MOUNT_DIR/$host/.last_backup 2> >(while read line; do echo -e "${Red}${line}${Reset}" >&2; done)
	else
		error "rsync failed" "${host}: skipping create snapshot"
	fi
	# One line per host and run. vanished = "file has vanished" (rsync exit 24):
	# rotating files that belong in backup_exclude.d/<host>, not in the backup.
	vanished=$(grep 'file has vanished' $hostlog | sort -u | wc -l)
	echo "`date '+%F %T'` $host tries=$i exit=$status snapshot=$snapshot vanished=$vanished" >> $LOG_DIR/runs.log
	rem_old="/sbin/zfs list -t snapshot -o name -H |awk -v keep=$(date -d "now -$KEEP_DAYS days" +"%Y%m%d") -F '[ @]' '/$host/ {date=substr(\$2,1,4) substr(\$2,6,2) substr(\$2,9,2); count[date]++; snap[date][count[date]]=\$0} END { for (key in count) { if ( key <= keep) { for ( prt in snap[key] ) { print snap[key][prt] }}} }' | xargs -r -n 1 /sbin/zfs destroy"
	debug "deleting all older than $KEEP_DAYS days old" "$rem_old"
	eval $rem_old 2> >(while read line; do echo -e "${Red}${line}${Reset}" >&2; done)
	rem_more_old="/sbin/zfs list -t snapshot -o name -H |awk -v keep=$(date -d "now -$KEEP_ALL_DAYS days" +"%Y%m%d") -F '[ @]' '/$host/ {date=substr(\$2,1,4) substr(\$2,6,2) substr(\$2,9,2); count[date]++; snap[date][count[date]]=\$0} END { for (key in count) { if (count[key] > 1 && key <= keep) { delete snap[key][count[key]]; for ( prt in snap[key] ) { print snap[key][prt] }}} }' | xargs -r -n 1 /sbin/zfs destroy"
	debug "keep only one snapshot older than $KEEP_ALL_DAYS days per day" "$rem_more_old"
	eval $rem_more_old 2> >(while read line; do echo -e "${Red}${line}${Reset}" >&2; done)
	rm -f $LOCK_DIR/$host 2> >(while read line; do echo -e "${Red}${line}${Reset}" >&2; done)
done

# vim: noexpandtab tabstop=2 shiftwidth=2 nowrap
