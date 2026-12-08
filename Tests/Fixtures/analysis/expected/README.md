# Reference outputs

Produced by `.github/workflows/validate-analysis.yml`, run
[48022135989](https://github.com/gunesbro/odak/actions/runs/48022135989) on commit c007dbc (branch
`v1.1/a3-validate`), and copied verbatim from the `compare` job's log (between the `----- BEGIN expected/… -----`
and `----- END … -----` markers). The four original fixtures' files are unchanged from run 47955548102.

- `<fixture>/fiji-spots.csv`, `fiji-cells.csv` — ImageJ 1.54f (`net.imagej:ij:1.54f`, sha256 `e5ee9b84…82fcd9`,
  Temurin JDK 21, Xvfb) running autoQC_counter.ijm @ 3af7b6a (sha256 `6dfcc235…7a90a`, Dialog block replaced as
  documented in ../README.md) through `autoqc_driver.ijm`. Numbers that are not integers are Java `%.17g` (shortest
  round-trip digits padded with zeros). For `chain` the cell ROIs were CellProfiler's cells from the same run.
- `<fixture>/cp-nuclei.rle`, `cp-cells.rle` — CellProfiler 4.2.8 (pip, Python 3.9, versions in
  `../cellprofiler-constraints.txt`) running `../cells.cppipe`, label TIFFs converted to the run-length text format.

The workflow fails when a new run's outputs differ from these files. Refresh them only from a workflow run and only
via a PR (see ../README.md), never by hand.
