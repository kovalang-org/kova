# Batch check directory receipt

`python3 tools/test.py fast` runs this receipt. The Zig compiler checks three relative package targets in one batch with `CPATH=inc`. All three import C and each has its own header; the middle one emits an error. Separate Zig checks from the package directories agree with the batch. From the batch's starting directory, a package root alone selects a decoy header, and making `CPATH` absolute adds a `c-left-out` error.

The port runs the package/source and C-header slice in one process. It compares all three command rows byte for byte, checks that each clean row reads its own macro, and checks the batch directory immediately after each row, before starting the next relative target. It does not run full body checking.
