#!/bin/sh

ovsctl() {
	/usr/share/openvswitch/scripts/ovs-ctl "$@"
}

ovnctl() {
	/usr/share/openvswitch/scripts/ovn-ctl "$@"
}

# True when the Open vSwitch kernel datapath is usable: either the loadable
# module is loaded (/sys/module/openvswitch) or OVS is built into the kernel
# (no sysfs entry on some kernels; ovs-dpctl probes via netlink).
ovs_kernel_ready() {
	if [ -d /sys/module/openvswitch ]; then
		return 0
	fi
	ovs-dpctl show >/dev/null 2>&1
}

log() {
	local n="$1"
	local f="/var/log/openvswitch/$1.log"

	while [ ! -s "$f" ]; do
		sleep 1
	done
	# -F (follow by name) so the forwarded stream survives log rotation
	tail -F "$f"  | sed -e "s/^/$n: /"
}

# ---------------------------------------------------------------------------
# Log rotation for /var/log/openvswitch/*.log  (cloudpods-ee#4161)
#
# ovn-ctl/ovs-ctl start the daemons with "-vfile:info --log-file=..." and
# nothing ever rotates them: on a busy node ovn-controller.log grew to 68G
# and filled the 78G system disk (kubelet eviction cannot reclaim hostPath
# files, and the ovn-controller pod tolerates the disk-pressure taint).
#
# Each start.sh mode owns its own log file(s) and runs a small rotation
# loop: rename + `ovs-appctl vlog/reopen` (the daemons support it, so no
# lines are lost and the space is freed immediately), gzip the rotated
# copy, keep OVN_LOG_KEEP generations.  Ownership matters because the
# host-ovn-controller / host-ovs-vswitchd / host-ovsdb-server pods share
# the same hostPath directory: each pod must rotate only what it owns.
# ---------------------------------------------------------------------------
OVN_LOG_DIR=/var/log/openvswitch
OVN_LOG_MAX_SIZE=${OVN_LOG_MAX_SIZE:-$((200 * 1024 * 1024))}
OVN_LOG_KEEP=${OVN_LOG_KEEP:-7}
OVN_LOG_CHECK_INTERVAL=${OVN_LOG_CHECK_INTERVAL:-60}

log_reopen() {
	local ctl
	for ctl in /var/run/openvswitch/*.ctl; do
		[ -S "$ctl" ] || continue
		ovs-appctl -t "$ctl" vlog/reopen >/dev/null 2>&1 || true
	done
}

log_rotate() {
	local name="$1"
	local f="$OVN_LOG_DIR/$name.log"
	local base="$OVN_LOG_DIR/$name"
	local size i next

	while true; do
		sleep "$OVN_LOG_CHECK_INTERVAL"
		size=$(stat -c %s "$f" 2>/dev/null) || continue
		[ "$size" -ge "$OVN_LOG_MAX_SIZE" ] || continue

		# shift old generations .N(.gz) -> .N+1(.gz), drop the oldest.
		# Rotated files are gzip-compressed right away, so the .gz form
		# must be matched too, otherwise every rotation overwrites .1.gz
		# and OVN_LOG_KEEP collapses to a single generation.  Bare names
		# only occur when a host logrotate co-exists with this loop.
		i=$OVN_LOG_KEEP
		while [ "$i" -ge 1 ]; do
			next=$((i + 1))
			if [ -f "$base.log.$i.gz" ]; then
				if [ "$i" -eq "$OVN_LOG_KEEP" ]; then
					rm -f "$base.log.$i.gz"
				else
					mv -f "$base.log.$i.gz" "$base.log.$next.gz"
				fi
			elif [ -f "$base.log.$i" ]; then
				if [ "$i" -eq "$OVN_LOG_KEEP" ]; then
					rm -f "$base.log.$i"
				else
					mv -f "$base.log.$i" "$base.log.$next"
				fi
			fi
			i=$((i - 1))
		done
		mv -f "$f" "$base.log.1"
		log_reopen
		gzip -f "$base.log.1" 2>/dev/null || true
	done
}

north() {
	local cnt
	local ipv6_mode=false

	# check is ipv6 cluster
	if [ "$1" = "ipv6" ]; then
		ipv6_mode=true
		shift
	fi

	local start_cmd="ovnctl start_northd \
		--db-nb-create-insecure-remote \
		--db-sb-create-insecure-remote"

	# ipv6 mode set ipv6 listen addr
	if [ "$ipv6_mode" = true ]; then
		start_cmd="$start_cmd \
			--db-nb-addr=\"[::]\" \
			--db-sb-addr=\"[::]\""
	fi

	eval "$start_cmd"

	log ovn-northd &
	log ovsdb-server-nb &
	log ovsdb-server-sb &

	log_rotate ovn-northd &
	log_rotate ovsdb-server-nb &
	log_rotate ovsdb-server-sb &

	while true; do
		sleep 7

		cnt="$(ovnctl status_northd | tee | grep 'is running' | wc -l)"
		if [ "$cnt" -lt 1 ]; then
			ovnctl status_northd
			return 1
		fi

		cnt="$(ovnctl status_ovsdb | tee | grep 'is running' | wc -l)"
		if [ "$cnt" -lt 2 ]; then
			ovnctl status_ovsdb
			return 1
		fi
	done
}

controller_get_ovn_remote() {
	local remote
	local q='"'

	remote="$(ovs-vsctl --bare get Open_vSwitch . external_ids:ovn-remote)"
	remote="${remote#$q}"
	remote="${remote%$q}"
	echo "$remote"
}

controller_test_ovn_remote() {
	local remote="$1"

	if [ -z "$remote" ]; then
		ovn-sbctl --timeout=3 find Chassis >/dev/null
	else
		ovn-sbctl --db="$remote" --timeout=3 find Chassis >/dev/null
	fi
}

controller() {
	local cnt
	local remote0 remote
	local stime etime elapsed

	# wait working ovn remote
	while true; do
		remote0="$(controller_get_ovn_remote)"
		stime="$(date +%s)"
		if controller_test_ovn_remote "$remote0"; then
			break
		fi
		etime="$(date +%s)"
		elapsed="$((etime - stime))"
		if [ "$elapsed" -lt 3 ]; then
			sleep "$((3 - elapsed))"
		fi
	done

	ovnctl start_controller

	log ovn-controller &
	log_rotate ovn-controller &

	while true; do
		sleep 7

		cnt="$(ovnctl status_controller | tee | grep 'is running' | wc -l)"
		if [ "$cnt" -lt 1 ]; then
			ovnctl status_controller
			return 1
		fi

		remote="$(controller_get_ovn_remote)"
		if [ "$remote" != "$remote0" ]; then
			echo "ovn-controller: ovn-remote changed from $remote0 to $remote" >&2
			return 1
		fi
		if ! controller_test_ovn_remote "$remote"; then
			return 1
		fi
	done
}

ovsdb() {
	while true; do
		ovsctl status | tee | grep 'ovsdb-server' | grep 'is running' >/dev/null
		if [ "$?" -ne 0 ]; then
			break
		fi
		echo "wait for ovsdb-server is not running" >&2
		sleep 1
	done

	ovsctl --no-ovs-vswitchd --no-monitor --system-id=random --db-file=/var/run/openvswitch/conf.db start

	log ovsdb-server &
	log_rotate ovsdb-server &

	while true; do
	    sleep 7
		ovsctl status | tee | grep 'ovsdb-server' | grep 'is running' >/dev/null
		if [ "$?" -ne 0 ]; then
			echo "ovsdb-server is not running" >&2
			return 1
		fi
	done
}

vswitchd() {
	# wait for kernel datapath (module or built-in), db.sock, and ovs-vswitchd not running
	while true; do
		if ovs_kernel_ready && [ -S /var/run/openvswitch/db.sock ]; then
			ovsctl status | tee | grep 'ovs-vswitchd' | grep 'is running' >/dev/null
			if [ "$?" -ne 0 ]; then
				break
			fi
		fi
		echo "wait for openvswitch kernel datapath and ovsdb db.sock ready and ovs-vswitchd is not running" >&2
		sleep 1
	done

	ovsctl --no-ovsdb-server --no-monitor --system-id=random start

	log ovs-vswitchd &
	log_rotate ovs-vswitchd &

	while true; do
	    sleep 7
		ovsctl status | tee | grep 'ovs-vswitchd' | grep 'is running' >/dev/null
		if [ "$?" -ne 0 ]; then
			echo "ovs-vswitchd is not running" >&2
			return 1
		fi
	done
}

if [ "$#" = 0 ]; then
	echo "usage: $0 [north|controller|ovsdb|vswitchd]" >&2
	exit 1
fi

mkdir -p /var/run/openvswitch
mkdir -p /var/log/openvswitch
"$@"
