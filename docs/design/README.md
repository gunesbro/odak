# Odak UI design reference

Exported copies of the Design canvas boards. The live canvas is the source of
truth: https://claude.ai/artifact/GD7KEVUnwfT3G5TTyg8srJ

Each `*.dc.html` file is one artboard: HTML/CSS markup plus a small script
whose `renderVals()` holds the palettes (`pal` dark/light) and the
English/Turkish strings (`L.en` / `L.tr`). Implementers read the markup for
layout, spacing, sizes and colours, and the `L` dictionaries for copy.
These files are reference material only; they are not built or shipped.
