# Third-party software

Odak's analysis (`Sources/LIFAnalysis`) is a Swift port of the methods below; no third-party code is linked into
the app. The validation workflow (`.github/workflows/validate-analysis.yml`) downloads and runs ImageJ, the
auto-QC counter macro and CellProfiler on synthetic test images only; they are not redistributed.

## ImageJ 1.54f

Public domain. <https://imagej.net/ij/>, source <https://github.com/imagej/ImageJ> (release 1.54f, commit 5addb754).

> ImageJ was developed at the National Institutes of Health by an employee of the Federal Government in the course
> of his official duties. Pursuant to Title 17, Section 105 of the United States Code, this software is not subject
> to copyright protection and is in the public domain.

Ported: RankFilters (median), GaussianBlur, MaximumFinder ("Find Maxima…"), FloatStatistics, the macro
language's number formatting.

## auto-QC counter (`autoQC_counter.ijm`)

MIT License, as stated in the macro's header, which reads "g.ball@dundee.ac.uk, Dundee Imaging Facility (2020)" and
"license: MIT License" (the repository ships no LICENSE file, so the MIT text below is the standard one). <https://github.com/graemeball/autoQC_counter>,
pinned at commit `3af7b6a25b8173e0ce12d33d9db3c87af6df0626`.
Singh F., Ball G., Ganley I. (2020) *Semi-automated quantitation of macroautophagy with the auto-QC counter*,
protocols.io, doi:10.17504/protocols.io.bnzamf2e.

> Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated
> documentation files (the "Software"), to deal in the Software without restriction, including without limitation
> the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to
> permit persons to whom the Software is furnished to do so, subject to the following conditions:
>
> The above copyright notice and this permission notice shall be included in all copies or substantial portions of
> the Software.
>
> THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO
> THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
> AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF
> CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS
> IN THE SOFTWARE.

Ported: the puncta detection and classification (median, DoG, per-cell Find Maxima, redMinimum, rThresh classes).

## CellProfiler 4.2.8, cellprofiler-core 4.2.8, centrosome 1.2.3

BSD 3-Clause License.
- CellProfiler: Copyright © 2003 - 2021 Broad Institute, Inc. All rights reserved.
  <https://github.com/CellProfiler/CellProfiler> (tag v4.2.8).
- cellprofiler-core: Copyright © 2003 - 2021 Broad Institute, Inc. All rights reserved.
  <https://github.com/CellProfiler/core> (tag v4.2.8).
- centrosome: Copyright © 2003 - 2019 Broad Institute, Inc. All rights reserved.
  <https://github.com/CellProfiler/centrosome> (v1.2.3).

Carpenter A.E. et al. (2006) *CellProfiler*, Genome Biology 7:R100. Jones T.R., Carpenter A.E., Golland P. (2005)
*Voronoi-based segmentation of cells on image manifolds*, CVBIA, LNCS 3765.

Ported: IdentifyPrimaryObjects, IdentifySecondaryObjects (Propagation), Threshold (Otsu), Smooth (Gaussian filter);
centrosome `propagate`, `fill_labeled_holes`, `binary_shrink`, `is_local_maximum`, `strel_disk`, `relabel`,
`smooth_with_function_and_mask`.

## scikit-image 0.18.3

BSD 3-Clause License. Copyright (C) 2019, the scikit-image team. All rights reserved.
<https://github.com/scikit-image/scikit-image>. Ported: `threshold_otsu`, `watershed`.

## SciPy 1.9.0

BSD 3-Clause License. Copyright (c) 2001-2002 Enthought, Inc. 2003-2022, SciPy Developers. All rights reserved.
<https://github.com/scipy/scipy>. Ported (`scipy.ndimage`): `gaussian_filter`, `correlate1d`, `map_coordinates`,
`spline_filter`, `label` numbering.

## NumPy

BSD 3-Clause License. Copyright (c) 2005-2022, NumPy Developers. All rights reserved. <https://numpy.org>.
Ported: `histogram`/`linspace` semantics and the pairwise summation order.

## fdlibm 5.3 and FreeBSD msun (`exp`, `log`)

Copyright (C) 1993, 2004 by Sun Microsystems, Inc. All rights reserved.

> Developed at SunSoft, a Sun Microsystems, Inc. business. Permission to use, copy, modify, and distribute this
> software is freely granted, provided that this notice is preserved.

---

The BSD 3-Clause terms (each project's LICENSE file, linked above, has its exact text; CellProfiler's and
centrosome's word the disclaimer for the Broad Institute): Redistribution and use in source and binary forms, with or without modification, are permitted provided that
the following conditions are met: (1) Redistributions of source code must retain the above copyright notice, this
list of conditions and the following disclaimer. (2) Redistributions in binary form must reproduce the above
copyright notice, this list of conditions and the following disclaimer in the documentation and/or other materials
provided with the distribution. (3) Neither the name of the copyright holder nor the names of its contributors may be
used to endorse or promote products derived from this software without specific prior written permission.
THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES,
INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY,
WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
