# Cold tasks

A fresh agent gets one of these, a `sloppy` binary and nothing else, and is told not to read anything but its own directory. A wrapper around the binary logs each command and what it said on stderr, so the count doesn't rest on the agent's memory. These cost tokens and vary from run to run, so they're run by hand, outside `test.sh`. What `test.sh` holds on to is `tests/habits`.

1. **Word count.** `wc.slop`: given a file path, print the 3 most frequent words, lowercased, one per line as `word count`. A missing file prints a message and exits with 1. At least one test of the counting function.
2. **Pipeline.** `pipeline.slop`: one task sends 1 to 100 down a channel, three workers square them and send them on, and the main task prints the sum, 338350.
3. **Dates.** `dates.slop`, using `time`: given two dates such as `2024-02-27` and `2024-03-02`, print the days between them and the date 30 days after the first. An invalid date prints a message and exits with 1. At least one test.
4. **HTTP.** `server.slop`, using `http`: `GET /users/:id` answers JSON for ids 1 and 2, a 404 with a JSON body for any other id, and a 400 for one that isn't a number.

One run of each, with Sonnet, so these say which way it went and not by how much:

| | Before `doc` and the messages | With both |
|---|---:|---:|
| Compiler runs | 99 | 27 |
| `check` runs | 72 | 4 |
| Errors seen | 320 | 0 |
| Of those, a name that doesn't exist | 202 | 0 |
| Tool calls | 153 | 46 |
| Tokens | 239,000 | 179,000 |
| Finished and working | 2 of 4: dates skipped `time`, and the server's every request got a 500 | 4 of 4 |

Not run yet, and worth adding: a `where` type with `check`, SQLite with a `UniqueViolation` mapped to a message, a Gooey counter with a replay.
