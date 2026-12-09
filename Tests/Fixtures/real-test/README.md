# Real-image test fixtures (temporary, branch `test/real-data`)

Three 768×768 crops of raw widefield images (ImageXpress Micro Confocal, 20x/0.45, 16-bit, 0.3509 µm/px; channels
DAPI, FITC = GFP, Texas Red = mCherry) of tandem-tagged mitophagy reporter cells, from

> Sample image data associated to "High-throughput image analysis of tandem-tagged mitophagy reporters in adherent
> cell lines" (MCB chapter). Zenodo, https://doi.org/10.5281/zenodo.20042892 — Creative Commons Attribution 4.0
> International.

Files used (plate 016-HIF1a-2024-002-AAL-dt): iMLS B04 site 1, OMP25 D07 site 1, TOM20 (oMLS) F10 site 1. Pixels are
unmodified crops. Same fixture format as `Tests/Fixtures/analysis` with `"punctaCells": "segmentation"` (end-to-end:
Odak counts in its own cells, the auto-QC macro in CellProfiler's cells).
