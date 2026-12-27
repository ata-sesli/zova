# again.sh: rebuild s1 and rerun what changed, then all crash suites once
P=~/.cache/zova-p3; W=~/.cache/zova-546; export TMPDIR=$P/ckpt/tmp
sed 's/^echo "== focused"; .*$/exit 0/' $P/546/suites.sh > $P/546/build1.sh
J=4 bash $P/546/build1.sh focused | tail -3; B=$P/546/s1/bin/test-cwal-membership-1; [ -x $B ] || exit 1
cd $W; eatmydata python3 -I $P/steal.py $W $P/546/s1/again 4 400 $B --only 'store_file_safety|cwal_strategy|schema_rule|read_set|outdated_schema|relocate_tests' | grep -v " pass "
R=4 bash $P/546/suites.sh crash
