# Mac shard plan

The 30-minute job timeout stays unchanged. Linux retains ten shards and its existing weights; only the old device file weight is divided between its two replacement files, preserving the combined 1101 seconds.

## Evidence

Source runs: [52869003250](https://github.com/fujibee/agmsg/actions/runs/52869003250) and [52878844087](https://github.com/fujibee/agmsg/actions/runs/52878844087). Parse each Mac job log's `bats timing: end tests/<file> at ... (<seconds>s, status 0)` lines. Take the maximum complete whole-file value across both runs, never an interrupted file's elapsed time. There are 207 measured source files and 34 without a complete Mac measurement. The latter are listed explicitly in `bats-file-seconds-macos.tsv`, with their Linux seconds and estimate: ceiling of the maximum Linux time from the same two runs multiplied by 1.65625, the median of 197 matched Mac/Linux pairs with positive Linux time. All planning weights are at least one second. These estimates are not Mac passes; refresh them after the first full Mac run.

`test_remote_device.bats` alone took 1240 seconds. Its 181 cases are moved byte-identically into 79 original-file cases and 102 recovery-file cases; setup and helpers are shared through `tests/helpers/remote-device.bash`. The split boundary is after old case 79. Timestamp intervals to/from that result in both Mac logs, with two seconds of additional file overhead per part, give planning estimates of 627 and 618 seconds. The new files have no independent CI Mac whole-file measurement yet. Helpers, test names, assertions and ordering within each part are retained.

The Mac jsonl contract on shard 5 took 102 seconds (34 results, four expected sqlite-specific skips). Reserve that in addition to Bats. Allow 30 seconds per job for normal setup, forensics, uploads and runner cleanup. On the source run shard 2 used about 15 seconds after Bats (forensics 2, uploads 3, checkout 1, runner cleanup 9), reaching the cap during normal cleanup. Shard 5 used about 11 seconds after its contract. No minutes-long post-test hang appeared. Both jobs completed every Bats file and their executed steps reported success even though their job conclusions were cancelled.

## Planned seconds

Each value includes its Bats files, 30 seconds setup/cleanup and, for shard 5, the 102-second contract. These are plans, not wall-time guarantees; runner variance and the newly extended sharding regression test require remeasurement.

| Mac shard | Planned seconds |
| --- | ---: |
| 1 | 1128 |
| 2 | 1128 |
| 3 | 1199 |
| 4 | 1146 |
| 5 | 1128 |
| 6 | 1128 |
| 7 | 1127 |
| 8 | 1127 |
| 9 | 1127 |
| 10 | 1127 |
| 11 | 1127 |
| 12 | 1127 |
| 13 | 1127 |
| 14 | 1127 |

Coverage is computed from the tree, including files absent from the table. The workflow uses the same Mac table and contract reservation when assigning and verifying all fourteen manifests. The Linux table remains the default. `test_ci_sharding.bats` pins both coverage and the complete Mac plan at no more than 1200 seconds per shard. No test is removed or newly skipped, and the existing daily/release/label gates stay unchanged.
