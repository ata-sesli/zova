| fs | stores | shape | readers | CWAL p50 µs (spread) | plain p50 µs (spread) | p50 | throughput | fsyncs CWAL/plain | peak WAL | read p99 | open |
|---|---:|---|---|---:|---:|---|---|---|---|---|---|
| btrfs | 0 | batch-1 | 0 | 8535.3 (7909-9152) | 8485.7 (8267-10522) | 101% pass | 101% pass | -/- | 100% pass | - | 709% FAIL |
| btrfs | 0 | single-main | 0 | 4720.9 (4320-5116) | 4937.4 (4824-13139) | 96% pass | 105% pass | -/- | 105% pass | - | 412% FAIL |
| btrfs | 1 | batch-2 | 0 | 45702.1 (44997-46420) | 34715.0 (34585-47981) | 132% FAIL | 77% FAIL | -/- | 95% pass | - | 566% |
| btrfs | 1 | cross-2 | 0 | 10740.7 (10272-11192) | 10439.6 (10054-10858) | 103% pass | 95% pass | -/- | 101% pass | - | 366% |
| btrfs | 1 | single-main | 0 | 4907.9 (4502-5094) | 4802.6 (4565-5204) | 102% pass | 97% pass | -/- | 97% pass | - | 441% |
| btrfs | 1 | single-store | 0 | 10702.8 (10480-11274) | 10140.7 (9445-10529) | 106% pass | 96% pass | -/- | 107% pass | - | 433% |
| btrfs | 3 | batch-4 | 0 | 223792.3 (198497-268270) | 187915.0 (151311-208070) | 119% FAIL | 83% FAIL | -/- | 74% pass | - | 340% |
| btrfs | 3 | cross-2 | 0 | 10517.8 (10420-11005) | 10495.2 (10286-10698) | 100% pass | 102% pass | -/- | 105% pass | - | 419% |
| btrfs | 3 | cross-4 | 0 | 22447.1 (22066-23102) | 21784.9 (20956-21912) | 103% pass | 92% pass | -/- | 89% pass | - | 346% |
| btrfs | 3 | single-main | 0 | 4839.9 (4562-5030) | 4770.9 (4520-5060) | 101% pass | 96% pass | -/- | 97% pass | - | 438% |
| btrfs | 3 | single-store | 0 | 10566.5 (10230-26396) | 10323.2 (10178-10850) | 102% pass | 98% pass | -/- | 107% pass | - | 343% |
| btrfs | 3 | cross-all | 2 | 22051.0 (21966-22488) | 21531.9 (21046-44340) | 102% pass | 100% pass | -/- | 99% pass | 117% FAIL | 323% |
| btrfs | 3 | cross-all | 2 +long | 22612.4 (22492-23231) | 21413.1 (20865-22054) | 106% pass | 95% pass | -/- | 116% pass | 147% FAIL | 329% |
| btrfs | 3 | cross-all | 2 +long-main | 22100.4 (20619-22890) | 21854.8 (21724-21965) | 101% pass | 100% pass | -/- | 137% FAIL | 133% FAIL | 415% |
| btrfs | 3 | cross-all | 8 | 22287.4 (21829-22594) | 21913.7 (21556-41899) | 102% pass | 98% pass | -/- | 96% pass | 112% FAIL | 328% |
| btrfs | 3 | cross-all | 16 | 20016.9 (19534-23312) | 20743.0 (20065-22043) | 96% pass | 106% pass | -/- | 102% pass | 128% FAIL | 334% |
| tmpfs | 0 | batch-1 | 0 | 3980.4 (3948-4016) | 3641.8 (3616-3820) | 109% pass | 92% pass | -/- | 100% pass | - | 159% FAIL |
| tmpfs | 0 | single-main | 0 | 20.1 (20-20) | 19.3 (19-20) | 104% pass | 96% pass | -/- | 100% pass | - | 159% FAIL |
| tmpfs | 1 | batch-2 | 0 | 36069.3 (35940-37093) | 25547.1 (25208-25788) | 141% FAIL | 71% FAIL | -/- | 95% pass | - | 164% |
| tmpfs | 1 | cross-2 | 0 | 147.8 (147-149) | 106.1 (106-107) | 139% FAIL | 72% FAIL | -/- | 100% pass | - | 166% |
| tmpfs | 1 | single-main | 0 | 20.4 (20-21) | 28.0 (28-29) | 73% pass | 136% pass | -/- | 100% pass | - | 165% |
| tmpfs | 1 | single-store | 0 | 123.4 (122-124) | 91.5 (91-92) | 135% FAIL | 74% FAIL | -/- | 100% pass | - | 166% |
| tmpfs | 3 | batch-4 | 0 | 159117.5 (158006-159597) | 107288.6 (106807-107918) | 148% FAIL | 69% FAIL | -/- | 86% pass | - | 172% |
| tmpfs | 3 | cross-2 | 0 | 149.5 (149-150) | 107.1 (106-108) | 140% FAIL | 72% FAIL | -/- | 100% pass | - | 173% |
| tmpfs | 3 | cross-4 | 0 | 590.4 (586-593) | 451.9 (449-456) | 131% FAIL | 76% FAIL | -/- | 87% pass | - | 172% |
| tmpfs | 3 | single-main | 0 | 20.5 (20-21) | 44.5 (44-45) | 46% pass | 209% pass | -/- | 100% pass | - | 173% |
| tmpfs | 3 | single-store | 0 | 124.2 (123-125) | 109.6 (109-110) | 113% FAIL | 87% FAIL | -/- | 100% pass | - | 172% |
| tmpfs | 3 | cross-all | 2 | 611.6 (610-614) | 468.6 (462-471) | 131% FAIL | 76% FAIL | -/- | 87% pass | 168% FAIL | 172% |
| tmpfs | 3 | cross-all | 2 +long | 1386.9 (1378-1416) | 1295.3 (1286-1303) | 107% pass | 93% pass | -/- | 111% pass | 223% FAIL | 172% |
| tmpfs | 3 | cross-all | 2 +long-main | 1385.5 (1382-1400) | 571.7 (569-573) | 242% FAIL | 42% FAIL | -/- | 569% FAIL | 209% FAIL | 173% |
| tmpfs | 3 | cross-all | 8 | 622.4 (613-623) | 470.0 (465-482) | 132% FAIL | 75% FAIL | -/- | 91% pass | 140% FAIL | 173% |
| tmpfs | 3 | cross-all | 16 | 641.7 (629-671) | 482.1 (472-491) | 133% FAIL | 75% FAIL | -/- | 89% pass | 159% FAIL | 174% |

Gate failures: 42
- btrfs stores=0 batch-1 readers=0: open 709% FAIL
- btrfs stores=0 single-main readers=0: open 412% FAIL
- btrfs stores=1 batch-2 readers=0: p50 132% FAIL
- btrfs stores=1 batch-2 readers=0: throughput 77% FAIL
- btrfs stores=3 batch-4 readers=0: p50 119% FAIL
- btrfs stores=3 batch-4 readers=0: throughput 83% FAIL
- btrfs stores=3 cross-all readers=2: read p99 117% FAIL
- btrfs stores=3 cross-all readers=2 +long: read p99 147% FAIL
- btrfs stores=3 cross-all readers=2 +long-main: peak WAL 137% FAIL
- btrfs stores=3 cross-all readers=2 +long-main: read p99 133% FAIL
- btrfs stores=3 cross-all readers=8: read p99 112% FAIL
- btrfs stores=3 cross-all readers=16: read p99 128% FAIL
- tmpfs stores=0 batch-1 readers=0: open 159% FAIL
- tmpfs stores=0 single-main readers=0: open 159% FAIL
- tmpfs stores=1 batch-2 readers=0: p50 141% FAIL
- tmpfs stores=1 batch-2 readers=0: throughput 71% FAIL
- tmpfs stores=1 cross-2 readers=0: p50 139% FAIL
- tmpfs stores=1 cross-2 readers=0: throughput 72% FAIL
- tmpfs stores=1 single-store readers=0: p50 135% FAIL
- tmpfs stores=1 single-store readers=0: throughput 74% FAIL
- tmpfs stores=3 batch-4 readers=0: p50 148% FAIL
- tmpfs stores=3 batch-4 readers=0: throughput 69% FAIL
- tmpfs stores=3 cross-2 readers=0: p50 140% FAIL
- tmpfs stores=3 cross-2 readers=0: throughput 72% FAIL
- tmpfs stores=3 cross-4 readers=0: p50 131% FAIL
- tmpfs stores=3 cross-4 readers=0: throughput 76% FAIL
- tmpfs stores=3 single-store readers=0: p50 113% FAIL
- tmpfs stores=3 single-store readers=0: throughput 87% FAIL
- tmpfs stores=3 cross-all readers=2: p50 131% FAIL
- tmpfs stores=3 cross-all readers=2: throughput 76% FAIL
- tmpfs stores=3 cross-all readers=2: read p99 168% FAIL
- tmpfs stores=3 cross-all readers=2 +long: read p99 223% FAIL
- tmpfs stores=3 cross-all readers=2 +long-main: p50 242% FAIL
- tmpfs stores=3 cross-all readers=2 +long-main: throughput 42% FAIL
- tmpfs stores=3 cross-all readers=2 +long-main: peak WAL 569% FAIL
- tmpfs stores=3 cross-all readers=2 +long-main: read p99 209% FAIL
- tmpfs stores=3 cross-all readers=8: p50 132% FAIL
- tmpfs stores=3 cross-all readers=8: throughput 75% FAIL
- tmpfs stores=3 cross-all readers=8: read p99 140% FAIL
- tmpfs stores=3 cross-all readers=16: p50 133% FAIL
- tmpfs stores=3 cross-all readers=16: throughput 75% FAIL
- tmpfs stores=3 cross-all readers=16: read p99 159% FAIL

| fs | stores | protocol | WAL before kB | recovery open µs | warm open µs |
|---|---:|---|---:|---:|---:|
| btrfs | 0 | cwal | 800 | 27271.4 | 22050.7 |
| btrfs | 0 | plain | 901 | 10710.0 | 4876.5 |
| btrfs | 3 | cwal | 4470 | 75037.9 | 24345.1 |
| btrfs | 3 | plain | 3796 | 25412.2 | 8281.0 |
| tmpfs | 0 | cwal | 4023 | 8711.9 | 3692.0 |
| tmpfs | 0 | plain | 4023 | 3415.4 | 2298.1 |
| tmpfs | 3 | cwal | 12006 | 24214.5 | 12144.4 |
| tmpfs | 3 | plain | 16182 | 11744.4 | 7076.5 |
