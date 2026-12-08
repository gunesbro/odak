# Reference outputs

Produced by `.github/workflows/validate-analysis.yml`, run
[48022135989](https://github.com/gunesbro/odak/actions/runs/48022135989) on commit c007dbc (branch
`v1.1/a3-validate`), and copied verbatim from the `compare` job's log (between the `----- BEGIN expected/… -----`
and `----- END … -----` markers). The four original fixtures' files are unchanged from run 47955548102. The
`real8-*` files (8-bit fixtures, Task A4) come from run
[48034132527](https://github.com/gunesbro/odak/actions/runs/48034132527) on commit 423498d (branch `v1.1/a4-realstats`);
that run reproduced every other fixture's files unchanged. `real8-clump` (Task A4 fix round 1) comes from run
[48063958409](https://github.com/gunesbro/odak/actions/runs/48063958409) on commit a31cb2c, which again reproduced every
other fixture's files unchanged.

- `<fixture>/fiji-spots.csv`, `fiji-cells.csv` — ImageJ 1.54f (`net.imagej:ij:1.54f`, sha256 `e5ee9b84…82fcd9`,
  Temurin JDK 21, Xvfb) running autoQC_counter.ijm @ 3af7b6a (sha256 `6dfcc235…7a90a`, Dialog block replaced as
  documented in ../README.md) through `autoqc_driver.ijm`. Numbers that are not integers are Java `%.17g` (shortest
  round-trip digits padded with zeros). For `chain` the cell ROIs were CellProfiler's cells from the same run.
- `<fixture>/cp-nuclei.rle`, `cp-cells.rle` — CellProfiler 4.2.8 (pip, Python 3.9, versions in
  `../cellprofiler-constraints.txt`) running `../cells.cppipe`, label TIFFs converted to the run-length text format.

The workflow fails when a new run's outputs differ from these files. Refresh them only from a workflow run and only
via a PR (see ../README.md), never by hand.

Fix round 2 (Task A4): `real12-clump/*` and, for every fixture, `cp-cytoplasm.fnv64` (FNV-1a 64 of CellProfiler's
float32 cytoplasm samples, then width and height) and `cp-thresholds.txt` (threshold_otsu of the loaded DAPI and of
the cytoplasm image in the CellProfiler job's environment) come from run
[48069892751](https://github.com/gunesbro/odak/actions/runs/48069892751) on commit 3ae12dd; every other file was
reproduced unchanged by that run.
