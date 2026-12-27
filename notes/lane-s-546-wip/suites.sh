# suites.sh <part: focused|crash>: every suite that #546 and #828 touch, once, in the SQLite invariants build. Env J (build jobs), R (workers)
P=~/.cache/zova-p3; W=~/.cache/zova-546; O1=$P/546/s1; export TMPDIR=$P/ckpt/tmp; cd $W; git log --oneline -1; git status --short | grep -v '^??'
d() { for f in "$@"; do echo database_${f}_tests; done; }
F=($(d schema_rule read_set outdated_schema store_file_safety cwal_strategy cwal_open_statement cwal_savepoint nested_begin transactions cwal_dead_commit cwal_joined_write cwal_failed_call cwal_temp_write cwal_membership notifications call_beside_write read_consistency concurrency footprint cwal_set cwal_default copy_consistency store_list checkpoint commit_protocol open_wait replication_protection moved_store relocate drop_lost bound_stores) online_index_tests online_index_api_tests)
C=(cwal/cwal_tests cwal/prepare_tests cwal/prepare_isolation_tests cwal/mw_process_tests cwal/tracking_tests cwal/replica_tests cwal/pin_tests)
R0=(replication_standby_tests replication_source_tests replication_token_tests replication_promote_prepares_tests replication_unbind_tests replication_bind_tests replication_prepare_source_tests replication_export_tests)
X=(replication_crash_tests online_index_crash_tests database_copy_crash_tests database_drop_lost_crash_tests database_relocate_crash_tests)
B=$O1/bin/test-cwal-membership-1
if [ "$1" = focused ]; then
rm -rf $P/546/s1; echo "== build"; NI=10 J=${J:-3} bash $P/filesonly.sh $W $O1 "${F[@]}" "${C[@]}" "${R0[@]}" "${X[@]}"; [ -x $B ] || exit 1
echo "== focused"; eatmydata python3 -I $P/steal.py $W $O1/focused ${R:-3} 900 $B --only '^(?!.*crash_tests)' | grep -v " pass "
else echo "== crash"; eatmydata python3 -I $P/steal.py $W $O1/crash ${R:-4} 1500 $B --only 'crash_tests' | grep -v " pass "; fi
