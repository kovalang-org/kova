# Written outputs receipt

The driver runs each command on two copies of its starting tree. It compares exit status, stdout, stderr and the remaining files, including bytes, permissions and symlink targets. Only the scratch-root spelling in the streams is normalized. A row skipped by the receipt names the reason.

- `check --apply` and `check --fixes` exercise the real edit pass, trial and source write code with a standalone parser/formatter adapter. The cases cover overlapping syntax edits, formatting advice and an unrelated code left after apply. They do not compare semantic checking or command dispatch.
- `init` exercises the command's filesystem work, not its CLI grammar. The row with two non-regular sources skips stderr: the existing compiler names the first in directory iteration order, while the port names the first by filename.
- `add` covers local paths, edits and reads of existing entries, exact manifest bytes (including CRLF), a symlinked manifest and error streams. Git setup and both command legs share the isolated, file-only Git configuration with hooks disabled; each side has an independent cache. Both successful Git cases must exit zero and write the selected version and content pin, not just match each other.
- `build` exercises publication, not artifact generation. The port leg receives a real executable compiled once by the existing compiler. The reference leg builds normally. The cases cover default and explicit destinations, aliases, existing files and links, and refusals. Package tests cover cancellation during publication, restoring a previous file or removing a new one, and retaining a backup when a restore fails. They also cover a staging collision and a renamed destination.

Run this receipt with `python3 tools/test.py fast --only compiler-receipts`. The runner builds the driver, runs `generate.py INPUT ROOT` with an empty input directory and the repository root, then calls `written_outputs receipt ABSOLUTE_KOVA INPUT`.
