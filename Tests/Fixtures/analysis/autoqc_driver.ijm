// autoqc_driver.ijm: runs the auto-QC counter (autoQC_counter.ijm @ 3af7b6a, MIT, Graeme Ball) headless on one
// Odak validation fixture and exports per-spot and per-cell CSVs. See README.md in this folder.
//
//   java -jar ij.jar -batch autoqc_driver.ijm "<fixtureDir>|<outDir>|<patched macro>|<pixel size>|<macro args>|<bit depth>"
//
// <patched macro> is the original macro with only its Dialog block replaced (patch_autoqc.sh); <macro args> is
// "grnCh,redCh,spotSize,peakNstd,redMinimumSD,rThresh" as text; <bit depth> is the fixture's (8 or 16). The driver:
// 1. opens <fixtureDir>/imagej.tif (an 8- or 16-bit, 3-channel hyperstack saved with mode=composite) and checks that it
//    is a CompositeImage in Composite mode (only then does the macro's run("Median...") filter every channel)
//    and that its calibration is exactly <pixel size> µm;
// 2. builds one ROI per cell from <fixtureDir>/cells.rle: label image, setThreshold(k, k), "Create Selection"
//    (ThresholdToSelection, a traced outline), and checks that each ROI's bounds equal the label's tight box and
//    that Roi.contains(x, y) equals the label mask at every pixel of that box; ROIs go to the ROI Manager in
//    label order, named "cell-<k>";
// 3. runs the patched macro on the fixture (single-image mode, as a user would after drawing the cells);
// 4. reads the results back without touching the macro's analysis: the macro adds, per cell, the cell ROI and
//    then its black, red and yellow spots as point selections to the analysed copy's overlay, and one row to its
//    Results table (renamed by the macro). R and G per spot are read with getPixel from the macro's own
//    median-filtered copy, as the macro reads them.
//
// Output: <outDir>/fiji-spots.csv (cell,x,y,class,red,green) and <outDir>/fiji-cells.csv
// (cell,X_tl,Y_tl,CellArea,nBlack,nRed,nYellow,redMinimum,redMinimum_d2s9), numbers as %.17g where they are not
// integers (Java's String.format, so every double round-trips).

args = split(getArgument(), "|");
if (args.length != 6) exit("usage: fixtureDir|outDir|patchedMacro|pixelSize|grnCh,redCh,spotSize,peakNstd,redMinimumSD,rThresh|bitDepth");
fixtureDir = args[0];
outDir = args[1];
macroPath = args[2];
pixelSize = parseFloat(args[3]);
macroArgs = args[4];
expectedBits = parseInt(args[5]);
if (expectedBits != 8 && expectedBits != 16) exit("bit depth must be 8 or 16, got " + args[5]);
macroValues = split(macroArgs, ",");
grnCh = parseInt(macroValues[0]);
redCh = parseInt(macroValues[1]);

if (getVersion() != "1.54f") fail("ImageJ " + getVersion() + ", expected 1.54f");
print("ImageJ " + getVersion() + ", Java " + getInfo("java.version"));
// A real ROI Manager, as a user has: in batch mode each macro interpreter would get its own hidden one, and the
// macro started by runMacro would see no ROIs. It is created before batch mode starts (Xvfb provides the display).
setBatchMode(false);
run("ROI Manager...");
roiManager("reset");
setBatchMode(true);

// 1. The fixture as a Composite-mode CompositeImage with the exact calibration.
open(fixtureDir + "/imagej.tif");
fixtureID = getImageID();
fixtureTitle = getTitle();
if (!is("composite")) fail("" + fixtureTitle + " did not open as a CompositeImage");
Stack.getDisplayMode(mode);
if (mode != "composite") fail("display mode is " + mode + ", expected composite");
Stack.getDimensions(width, height, nc, nz, nt);
if (nc != 3 || nz != 1 || nt != 1 || bitDepth() != expectedBits) fail("expected a " + expectedBits + "-bit image with 3 channels, 1 slice, 1 frame, got " + bitDepth() + "-bit");
// The TIFF's resolution rational only approximates most pixel sizes (e.g. 0.142045... um), so the calibration is
// set explicitly from the manifest's text, as a user would in Image > Properties, and checked bit for bit.
getPixelSize(unit, pw, ph);
print("TIFF calibration: " + String.format("%.17g", pw) + " x " + String.format("%.17g", ph) + " " + unit);
setVoxelSize(pixelSize, pixelSize, 1, "micron");
getVoxelSize(pw, ph, pd, unit);
if (pw != pixelSize || ph != pixelSize) fail("pixel size " + pw + " x " + ph + " " + unit + ", expected " + pixelSize);
getPixelSize(unit, pw, ph);
if (pw != pixelSize || ph != pixelSize) fail("getPixelSize " + pw + " x " + ph + ", expected " + pixelSize);
print(fixtureTitle + ": " + width + "x" + height + ", " + bitDepth() + "-bit, " + nc + " channels, composite, pixel " + String.format("%.17g", pw) + " " + unit);

// 2. Cell ROIs traced from the label runs.
newImage("odak-cell-labels", "16-bit black", width, height, 1);
labelsID = getImageID();
lines = split(File.openAsString(fixtureDir + "/cells.rle"), "\n");
maxLabels = 4096;
minX = newArray(maxLabels); minY = newArray(maxLabels); maxX = newArray(maxLabels); maxY = newArray(maxLabels);
area = newArray(maxLabels);
Array.fill(minX, width); Array.fill(minY, height); Array.fill(maxX, -1); Array.fill(maxY, -1);
nLabels = 0;
for (i = 0; i < lines.length; i++) {
	if (lengthOf(lines[i]) == 0 || startsWith(lines[i], "#")) continue;
	run_ = split(lines[i], " ");
	y = parseInt(run_[0]); x0 = parseInt(run_[1]); n = parseInt(run_[2]); k = parseInt(run_[3]);
	if (k <= 0 || k >= maxLabels) fail("label " + k + " out of range");
	for (x = x0; x < x0 + n; x++) setPixel(x, y, k);
	minX[k] = minOf(minX[k], x0); maxX[k] = maxOf(maxX[k], x0 + n - 1);
	minY[k] = minOf(minY[k], y); maxY[k] = maxOf(maxY[k], y);
	area[k] += n;
	nLabels = maxOf(nLabels, k);
}
if (roiManager("count") > 0) roiManager("reset");
nCells = 0;
for (k = 1; k <= nLabels; k++) {
	if (area[k] == 0) continue;
	selectImage(labelsID);
	setThreshold(k, k);
	run("Create Selection");
	if (selectionType() == -1) fail("no selection for label " + k);
	Roi.getBounds(bx, by, bw, bh);
	if (bx != minX[k] || by != minY[k] || bw != maxX[k] - minX[k] + 1 || bh != maxY[k] - minY[k] + 1)
		fail("ROI " + k + " bounds " + bx + "," + by + "," + bw + "," + bh + " differ from the label's box");
	inside = 0;
	for (y = by; y < by + bh; y++) {
		for (x = bx; x < bx + bw; x++) {
			c = Roi.contains(x, y);
			m = (getPixel(x, y) == k);
			if (c != m) fail("ROI " + k + " contains(" + x + "," + y + ")=" + c + " but mask=" + m);
			inside += c;
		}
	}
	if (inside != area[k]) fail("ROI " + k + " covers " + inside + " px, label has " + area[k]);
	// The macro measures through the ROI's mask (getStatistics); on this uncalibrated label image the area is the
	// mask's pixel count, and its mean must be exactly k.
	getStatistics(maskArea, maskMean);
	if (maskArea != area[k] || maskMean != k) fail("ROI " + k + " mask: " + maskArea + " px, mean " + maskMean);
	Roi.setName("cell-" + k);
	roiManager("add");
	nCells++;
	run("Select None");
	resetThreshold();
}
selectImage(labelsID);
close();
print("ROIs: " + nCells + " (bounds and masks equal to the labels)");

// 3. The macro, single-image mode, on the fixture.
selectImage(fixtureID);
runMacro(macroPath, macroArgs);

// 4. Read back. The macro ends with setBatchMode("exit and display"); the analysed copy is the open image other
// than the fixture that has an overlay.
setBatchMode(true);
analysedID = 0;
titles = getList("image.titles");
for (i = 0; i < titles.length; i++) {
	selectImage(titles[i]);
	if (getImageID() != fixtureID && Overlay.size > 0) analysedID = getImageID();
}
if (analysedID == 0) fail("no analysed image with an overlay (open: " + String.join(titles) + ")");
selectImage(analysedID);
// Overlay layout: per cell its ROI, then its black, red and yellow point selections. For a cell without maxima the
// macro skips `selectImage(inpID)` and adds those three (empty) selections to the DoG image instead, so that cell
// contributes its ROI only; its Results row must then say 0/0/0.
cellItem = newArray(nCells);
pointItems = newArray(nCells);
nItems = Overlay.size;
r = -1;
for (i = 0; i < nItems; i++) {
	Overlay.activateSelection(i);
	if (selectionType() == 10) {
		if (r < 0) fail("overlay starts with a point selection");
		pointItems[r]++;
	} else {
		r++;
		if (r >= nCells) fail("overlay has more than " + nCells + " cell ROIs");
		cellItem[r] = i;
	}
	run("Select None");
}
if (r != nCells - 1) fail("overlay has " + (r + 1) + " cell ROIs, expected " + nCells);
// The macro renames the Results window (IJ.renameResults); with no window shown, as here, the table stays "Results".
resultsTitle = "Results-autoQC-redCh" + redCh + "_grnCh" + grnCh + ".csv";
if (!isOpen(resultsTitle)) resultsTitle = "Results";
headings = split(Table.headings(resultsTitle), "\t");
areaColumn = "";
for (i = 0; i < headings.length; i++) if (startsWith(headings[i], "CellArea_")) areaColumn = headings[i];
if (areaColumn == "") fail("no CellArea_ column in " + resultsTitle);
if (Table.size(resultsTitle) != nCells) fail("" + Table.size(resultsTitle) + " result rows, expected " + nCells);

classes = newArray("black", "red", "yellow");
spots = "cell,x,y,class,red,green\n";
cells = "cell,X_tl,Y_tl,CellArea,nBlack,nRed,nYellow,redMinimum,redMinimum_d2s9\n";
total = 0;
for (r = 0; r < nCells; r++) {
	selectImage(analysedID);
	Overlay.activateSelection(cellItem[r]);
	name = Roi.getName;
	run("Select None");
	if (name != Table.getString("CellROI", r, resultsTitle)) fail("overlay cell " + name + " != results row " + r);
	cell = parseInt(replace(name, "cell-", ""));
	counts = newArray(3);
	if (pointItems[r] != 3 && pointItems[r] != 0) fail("cell " + name + " has " + pointItems[r] + " point selections");
	for (c = 0; c < pointItems[r]; c++) {
		selectImage(analysedID);
		Overlay.activateSelection(cellItem[r] + 1 + c);
		if (selectionType() != 10) fail("overlay item " + (cellItem[r] + 1 + c) + " is not a point selection");
		getSelectionCoordinates(xs, ys);
		run("Select None");
		for (i = 0; i < xs.length; i++) {
			Stack.setChannel(redCh);
			red = getPixel(xs[i], ys[i]);
			Stack.setChannel(grnCh);
			green = getPixel(xs[i], ys[i]);
			spots = spots + cell + "," + xs[i] + "," + ys[i] + "," + classes[c] + "," + red + "," + green + "\n";
		}
		counts[c] = xs.length;
		total += xs.length;
	}
	nBlack = Table.get("nBlack", r, resultsTitle);
	nRed = Table.get("nRed", r, resultsTitle);
	nYellow = Table.get("nYellow", r, resultsTitle);
	if (nBlack != counts[0] || nRed != counts[1] || nYellow != counts[2]) fail("overlay counts differ from the results table in row " + r);
	redMinimum = Table.get("redMinimum", r, resultsTitle);
	cells = cells + cell + "," + Table.getString("X_tl", r, resultsTitle) + "," + Table.getString("Y_tl", r, resultsTitle) + ","
		+ String.format("%.17g", Table.get(areaColumn, r, resultsTitle)) + "," + nBlack + "," + nRed + "," + nYellow + ","
		+ String.format("%.17g", redMinimum) + "," + d2s(redMinimum, 9) + "\n";
}
File.saveString(spots, outDir + "/fiji-spots.csv");
File.saveString(cells, outDir + "/fiji-cells.csv");
print("spots: " + total + " in " + nCells + " cells -> " + outDir);

// Prints the message (an ImageJ dialog would block a display-less CI run) and stops.
function fail(message) {
	print("error: " + message);
	exit("error: " + message);
}
