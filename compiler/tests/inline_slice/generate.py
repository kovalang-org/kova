#!/usr/bin/env python3
"""Write the inline slice's programs: the seam corpus's out-of-line program (one callee kept,
one forced out of line) and its growth-budget program (sixty calls to one mid-sized callee in
a loop).

  generate.py REPOSITORY OUT
"""

import sys
from pathlib import Path

root, out = Path(sys.argv[1]), Path(sys.argv[2])
sys.path.insert(0, str(root / 'tools/selfhost'))
import seam_corpus  # noqa: E402

seam_corpus.out_of_line(out)
seam_corpus.budget(out)
