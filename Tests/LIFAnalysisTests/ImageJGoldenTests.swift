//  How ImageJGolden.swift was made — every expected value there comes from ImageJ itself, not from this port:
//
//    git clone https://github.com/imagej/ImageJ && cd ImageJ && git checkout 5addb754   # 1.54f release
//    mkdir ../ij && javac -nowarn -encoding UTF-8 -d ../ij -sourcepath . ij/ImageJ.java ij/plugin/filter/*.java \
//        ij/plugin/*.java ij/macro/*.java && cp IJ_Props.txt ../ij/
//    javac -cp ../ij GoldGen.java && xvfb-run -a java -cp ../ij:. GoldGen | grep -v '^Picked up ' > ImageJGolden.swift
//
//  GoldGen.java (below) runs RankFilters, GaussianBlur, MaximumFinder ("Find Maxima..." through IJ.run, so the
//  PlugInFilterRunner ROI handling is ImageJ's), FloatStatistics, and steps 3b–3e of autoQC_counter.ijm @ 3af7b6a
//  through ImageJ's macro interpreter (the macro's own statements, cell ROIs from the ROI Manager). It also contains a
//  Java port of SyntheticLC3.swift so the synthetic fixtures have ImageJ reference results.
//
// // GoldGen: produces Tests/LIFAnalysisTests/ImageJGolden.swift from ImageJ 1.54f (commit 5addb754).
// // Build: javac -cp <ij-1.54f classes> GoldGen.java; run under Xvfb: xvfb-run -a java -cp <ij>:. GoldGen > ImageJGolden.swift
// // Every expected value in the Swift file is computed by ImageJ's own classes (RankFilters, GaussianBlur,
// // MaximumFinder, FloatStatistics/ShortStatistics) or by the auto-QC macro's own statements run in ImageJ's
// // macro interpreter.
// import ij.*;
// import ij.process.*;
// import ij.gui.*;
// import ij.measure.*;
// import ij.plugin.filter.*;
// import ij.plugin.frame.RoiManager;
// import java.util.*;
// import java.awt.Rectangle;
//
// public class GoldGen {
//     static StringBuilder out = new StringBuilder();
//     static List<String> recorded = new ArrayList<>();
//     static ImageProcessor grabbedDog, grabbedMedianGreen, grabbedMedianRed;
//     public static String record(String s) { recorded.add(s); return ""; }
//     public static String grab() {
//         ImagePlus dog = WindowManager.getImage("redSpotImage");
//         ImagePlus work = WindowManager.getImage("work");
//         grabbedDog = dog.getProcessor().duplicate();
//         grabbedMedianGreen = work.getStack().getProcessor(1).duplicate();
//         grabbedMedianRed = work.getStack().getProcessor(2).duplicate();
//         return "";
//     }
//
//     static String hexFloats(float[] a) {
//         StringBuilder sb = new StringBuilder();
//         for (float f : a) sb.append(String.format("%08x", Float.floatToRawIntBits(f)));
//         return sb.toString();
//     }
//     static String hexShorts(short[] a) {
//         StringBuilder sb = new StringBuilder();
//         for (short s : a) sb.append(String.format("%04x", s & 0xffff));
//         return sb.toString();
//     }
//     static String hexMask(boolean[] a) {
//         StringBuilder sb = new StringBuilder();
//         for (boolean b : a) sb.append(b ? '1' : '0');
//         return sb.toString();
//     }
//     static String dbl(double d) { return String.format("0x%016x", Double.doubleToRawLongBits(d)); }
//     static void line(String s) { out.append(s).append('\n'); }
//     static void str(String name, String value) {
//         line("    static let " + name + " = \"" + value + "\"");
//     }
//
//     // A mask -> ImageJ ROI whose contains()/getMask()/getBounds() equal the mask (verified).
//     static Roi maskToRoi(boolean[] m, int w, int h) {
//         ByteProcessor bp = new ByteProcessor(w, h);
//         for (int i = 0; i < w * h; i++) bp.set(i, m[i] ? 255 : 0);
//         bp.setThreshold(255, 255, ImageProcessor.NO_LUT_UPDATE);
//         Roi roi = new ThresholdToSelection().convert(bp);
//         int minX = w, minY = h, maxX = -1, maxY = -1;
//         for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) {
//             boolean c = roi.contains(x, y);
//             if (c != m[y * w + x]) throw new RuntimeException("roi.contains differs from mask at " + x + "," + y);
//             if (c) { minX = Math.min(minX, x); minY = Math.min(minY, y); maxX = Math.max(maxX, x); maxY = Math.max(maxY, y); }
//         }
//         Rectangle b = roi.getBounds();
//         if (b.x != minX || b.y != minY || b.width != maxX - minX + 1 || b.height != maxY - minY + 1)
//             throw new RuntimeException("roi bounds differ from mask bbox: " + b);
//         ImageProcessor rm = roi.getMask();
//         for (int y = 0; y < b.height; y++) for (int x = 0; x < b.width; x++) {
//             boolean inMask = rm == null || rm.get(x, y) != 0;
//             if (inMask != m[(y + b.y) * w + x + b.x]) throw new RuntimeException("roi mask differs");
//         }
//         return roi;
//     }
//
//     static boolean[] ellipse(int w, int h, double cx, double cy, double rx, double ry) {
//         boolean[] m = new boolean[w * h];
//         for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) {
//             double dx = (x - cx) / rx, dy = (y - cy) / ry;
//             m[y * w + x] = dx * dx + dy * dy <= 1.0;
//         }
//         return m;
//     }
//
//     static String pointsString(java.awt.Polygon p) {
//         StringBuilder sb = new StringBuilder();
//         if (p == null) return "";
//         for (int i = 0; i < p.npoints; i++) {
//             if (i > 0) sb.append(';');
//             sb.append(p.xpoints[i]).append(',').append(p.ypoints[i]);
//         }
//         return sb.toString();
//     }
//
//     // Find Maxima exactly as a macro does it: run("Find Maxima...", "prominence=… output=[Point Selection]")
//     static String findMaximaViaCommand(FloatProcessor fp, String prominence, Roi roi) {
//         ImagePlus imp = new ImagePlus("maxima-input", fp.duplicate());
//         if (roi != null) imp.setRoi((Roi) roi.clone()); else imp.deleteRoi();
//         IJ.run(imp, "Find Maxima...", "prominence=" + prominence + " output=[Point Selection]");
//         Roi r = imp.getRoi();
//         if (r == null || r.getType() != Roi.POINT) return "";
//         return pointsString(r.getPolygon());
//     }
//
//     static void runPipeline(String n, ShortProcessor g, ShortProcessor r, int w, int h, double pixelSize,
//                             boolean[][] cells, boolean emitInputs) throws Exception {
//             ImageStack st = new ImageStack(w, h);
//             st.addSlice("green", g);
//             st.addSlice("red", r);
//             ImagePlus imp0 = new ImagePlus(n, st);
//             imp0.setDimensions(2, 1, 1);
//             CompositeImage imp = new CompositeImage(imp0, IJ.COMPOSITE);
//             Calibration cal = imp.getCalibration();
//             cal.pixelWidth = pixelSize; cal.pixelHeight = pixelSize; cal.setUnit("micron");
//             RoiManager rm = RoiManager.getInstance();
//             if (rm == null) rm = new RoiManager();
//             rm.reset();
//             for (boolean[] c : cells) rm.addRoi(maskToRoi(c, w, h));
//             imp.show();
//             WindowManager.setTempCurrentImage(imp);
//             // Steps 3b-3e of autoQC_counter.ijm @ 3af7b6a (single-image mode), statements copied verbatim,
//             // with print() added to expose the values and the DoG image kept open.
//             String macro = String.join("\n",
//                 "grnCh = 1; redCh = 2; peakNstd = 2; redMinimumSD = 1; rThresh = 2; spotSize = 0.1; DoGmultiplier = 5;",
//                 "setBatchMode(true);",
//                 "nRois = roiManager('count');",
//                 "run('Select None');",
//                 "imageTitle = getTitle();",
//                 "run('Duplicate...', 'duplicate');",
//                 "inpID = getImageID();",
//                 "rename('work');",
//                 "run('Select None');",
//                 "run('Median...', 'radius=1');",
//                 "Stack.setChannel(redCh);",
//                 "redSpotImageID = dogFilter(inpID, spotSize, DoGmultiplier);",
//                 "rename('redSpotImage');",
//                 "for (r = 0; r < nRois; r++) {",
//                 "  selectImage(inpID);",
//                 "  roiManager('select', r);",
//                 "  Stack.setChannel(redCh);",
//                 "  getStatistics(area, mean, min, max, std);",
//                 "  redMinimum = mean + (std * redMinimumSD);",
//                 "  selectImage(redSpotImageID);",
//                 "  run('Select None');",
//                 "  getStatistics(area, mean2, min, max, std2);",
//                 "  peakThresh = peakNstd * std2;",
//                 "  roiManager('select', r);",
//                 "  arg = 'prominence=' + peakThresh + ' output=[Point Selection]';",
//                 "  run('Find Maxima...', arg);",
//                 "  s = '';",
//                 "  if (selectionType == 10) {",
//                 "    getSelectionCoordinates(xc, yc);",
//                 "    selectImage(inpID); run('Select None');",
//                 "    Stack.setChannel(grnCh);",
//                 "    iGrn = newArray(xc.length); for (i = 0; i < xc.length; i++) iGrn[i] = getPixel(xc[i], yc[i]);",
//                 "    Stack.setChannel(redCh);",
//                 "    iRed = newArray(xc.length); for (i = 0; i < xc.length; i++) iRed[i] = getPixel(xc[i], yc[i]);",
//                 "    for (i = 0; i < xc.length; i++) {",
//                 "      if (iRed[i] < redMinimum) c = 'black'; else if (iRed[i] > iGrn[i]*rThresh) c = 'red'; else c = 'yellow';",
//                 "      if (i > 0) s = s + ';';",
//                 "      s = s + xc[i] + ',' + yc[i] + ',' + iRed[i] + ',' + iGrn[i] + ',' + c;",
//                 "    }",
//                 "  }",
//                 "  call('GoldGen.record', 'CELL\\t' + r + '\\t' + d2s(mean, 9) + '\\t' + d2s(std, 9) + '\\t' + d2s(redMinimum, 9) + '\\t' + arg + '\\t' + s);",
//                 "  run('Select None');",
//                 "}",
//                 "function dogFilter(inputImageID, scale, multiplier) {",
//                 "\tselectImage(inputImageID);",
//                 "\toutputTitle = \"DoG\" + scale + \"x\" + multiplier + \"_\" + getTitle();",
//                 "\trun(\"Select None\");",
//                 "\trun(\"Duplicate...\", \" \");",
//                 "\trun(\"32-bit\");",
//                 "\tbaseImageID = getImageID;",
//                 "\trun(\"Duplicate...\", \" \");",
//                 "\trun(\"Gaussian Blur...\", \"sigma=\" + scale + \" scaled\");",
//                 "\trename(\"dogTemp1\");",
//                 "\tselectImage(baseImageID);",
//                 "\tscale2 = scale * multiplier;",
//                 "\trun(\"Gaussian Blur...\", \"sigma=\" + scale2 + \" scaled\");",
//                 "\trename(\"dogTemp2\");",
//                 "\timageCalculator(\"Subtract create 32-bit\", \"dogTemp1\",\"dogTemp2\");",
//                 "\toutputImageID = getImageID;",
//                 "\trename(outputTitle);",
//                 "\tselectWindow(\"dogTemp1\");",
//                 "\tclose();",
//                 "\tselectWindow(\"dogTemp2\");",
//                 "\tclose();",
//                 "\treturn outputImageID;",
//                 "}",
//                 "call('GoldGen.grab');",
//                 "setBatchMode(false);");
//             recorded.clear(); grabbedDog = null;
//             IJ.runMacro(macro);
//             if (grabbedDog == null) throw new RuntimeException("macro images missing");
//             ImageStatistics ds = new FloatStatistics(grabbedDog, Measurements.MEAN + Measurements.STD_DEV, null);
//             line("    static let " + n + "Width = " + w + ", " + n + "Height = " + h + ", " + n + "PixelSize = " + pixelSize);
//             if (emitInputs) {
//                 str(n + "Green", hexShorts((short[]) g.getPixels()));
//                 str(n + "Red", hexShorts((short[]) r.getPixels()));
//             } else {
//                 line("    static let " + n + "InputHash: UInt64 = " + String.format("0x%016x", fnv((short[]) r.getPixels(), (short[]) g.getPixels())));
//             }
//             if (emitInputs) {
//                 str(n + "MedianGreen", hexShorts((short[]) grabbedMedianGreen.getPixels()));
//                 str(n + "MedianRed", hexShorts((short[]) grabbedMedianRed.getPixels()));
//                 str(n + "DoG", hexFloats((float[]) grabbedDog.getPixels()));
//             } else {
//                 line("    static let " + n + "DoGHash: UInt64 = " + String.format("0x%016x", fnvFloats((float[]) grabbedDog.getPixels())));
//             }
//             line("    static let " + n + "DoGStd: UInt64 = " + dbl(ds.stdDev));
//             line("    static let " + n + "Cells: [String] = [");
//             for (boolean[] c : cells) if (emitInputs) line("        \"" + hexMask(c) + "\",");
//             line("    ]");
//             line("    /// Per cell: mean, std, redMinimum (macro d2s 9 decimals), Find Maxima argument, spots \"x,y,R,G,class\".");
//             line("    static let " + n + "Results: [(mean: String, std: String, redMinimum: String, argument: String, spots: String)] = [");
//             for (String l : recorded) {
//                 if (!l.startsWith("CELL\t")) continue;
//                 String[] f = l.split("\t", -1);
//                 line("        (\"" + f[2] + "\", \"" + f[3] + "\", \"" + f[4] + "\", \"" + f[5] + "\", \"" + f[6] + "\"),");
//             }
//             line("    ]");
//             imp.changes = false; imp.close();
//     }
//
//     static long fnvFloats(float[] a) {
//         long hsh = 0xcbf29ce484222325L;
//         for (float f : a) { hsh ^= (Float.floatToRawIntBits(f) & 0xffffffffL); hsh *= 0x100000001b3L; }
//         return hsh;
//     }
//     static long fnv(short[] a, short[] b) {
//         long hsh = 0xcbf29ce484222325L;
//         for (short[] arr : new short[][] { a, b }) for (short s : arr) { hsh ^= (s & 0xffff); hsh *= 0x100000001b3L; }
//         return hsh;
//     }
//
//     // Java port of Tests/LIFAnalysisTests/SyntheticLC3.swift (same arithmetic, same order).
//     static long smState;
//     static long smNext() {
//         smState += 0x9E3779B97F4A7C15L;
//         long z = smState;
//         z = (z ^ (z >>> 30)) * 0xBF58476D1CE4E5B9L;
//         z = (z ^ (z >>> 27)) * 0x94D049BB133111EBL;
//         return z ^ (z >>> 31);
//     }
//     static double smUniform() { return (smNext() >>> 11) * 0x1p-53; }
//     static boolean inside(double[] e, double x, double y, double shrink, double scale) {
//         double dx = (x - e[0]) / (e[2] * scale - shrink), dy = (y - e[1]) / (e[3] * scale - shrink);
//         return dx * dx + dy * dy <= 1;
//     }
//     static void synthetic(String n, long seed, int cells, int spots, int width, int height, double pixelSize, double maxValue) throws Exception {
//         smState = seed;
//         int nc = Math.max(cells, 0);
//         int cols = 1; while (cols * cols < nc) cols++;
//         int rows = nc == 0 ? 1 : (nc + cols - 1) / cols;
//         int tileW = width / cols, tileH = height / rows;
//         List<double[]> ell = new ArrayList<>();
//         for (int c = 0; c < nc; c++) {
//             int col = c % cols, row = c / cols;
//             double cx = (double) (col * tileW) + (double) tileW / 2 + (smUniform() * 4 - 2);
//             double cy = (double) (row * tileH) + (double) tileH / 2 + (smUniform() * 4 - 2);
//             double rx = (double) tileW * (0.38 + smUniform() * 0.04);
//             double ry = (double) tileH * (0.38 + smUniform() * 0.04);
//             ell.add(new double[] { cx, cy, rx, ry });
//         }
//         List<int[]> truth = new ArrayList<>(); // x, y, cell, isRed
//         for (int c = 0; c < nc; c++) {
//             double[] e = ell.get(c);
//             int placed = 0, attempts = 0;
//             while (placed < spots && attempts < 400) {
//                 attempts++;
//                 int x = (int) Math.floor(e[0] - e[2] + smUniform() * 2 * e[2]);
//                 int y = (int) Math.floor(e[1] - e[3] + smUniform() * 2 * e[3]);
//                 if (!(x >= 0 && y >= 0 && x < width && y < height && inside(e, x, y, 4, 1))) continue;
//                 boolean ok = true;
//                 for (int[] t : truth) if ((t[0] - x) * (t[0] - x) + (t[1] - y) * (t[1] - y) < 64) { ok = false; break; }
//                 if (!ok) continue;
//                 truth.add(new int[] { x, y, c + 1, placed % 2 == 0 ? 1 : 0 });
//                 placed++;
//             }
//         }
//         double[] red = new double[width * height], green = new double[width * height], nuc = new double[width * height];
//         Arrays.fill(red, 60.0); Arrays.fill(green, 80.0); Arrays.fill(nuc, 50.0);
//         boolean[][] masks = new boolean[nc][width * height];
//         for (int y = 0; y < height; y++) for (int x = 0; x < width; x++) {
//             int i = y * width + x;
//             for (int c = 0; c < nc; c++) {
//                 double[] e = ell.get(c);
//                 if (!inside(e, x, y, 0, 1)) continue;
//                 masks[c][i] = true; red[i] = 200.0; green[i] = 250.0;
//                 if (inside(e, x, y, 0, 0.35)) nuc[i] = 1500.0;
//             }
//         }
//         int window = 12; double s2 = 2.0 * 2.0;
//         for (int[] t : truth) {
//             double ra = t[3] == 1 ? 1600.0 : 1200.0, ga = t[3] == 1 ? 100.0 : 1400.0;
//             for (int y = Math.max(t[1] - window, 0); y <= Math.min(t[1] + window, height - 1); y++)
//                 for (int x = Math.max(t[0] - window, 0); x <= Math.min(t[0] + window, width - 1); x++) {
//                     double d2 = (double) ((x - t[0]) * (x - t[0]) + (y - t[1]) * (y - t[1]));
//                     double q = 1 + d2 / s2;
//                     red[y * width + x] += ra / (q * q);
//                     green[y * width + x] += ga / (q * q);
//                 }
//         }
//         ShortProcessor rp = finish(red, width, height, maxValue), gp = finish(green, width, height, maxValue);
//         finish(nuc, width, height, maxValue);
//         StringBuilder ts = new StringBuilder();
//         for (int[] t : truth) ts.append(t[0]).append(',').append(t[1]).append(',').append(t[2]).append(t[3] == 1 ? ",red;" : ",yellow;");
//         line("    static let " + n + "Truth = \"" + ts + "\"");
//         runPipeline(n, gp, rp, width, height, pixelSize, masks, false);
//     }
//     static ShortProcessor finish(double[] a, int w, int h, double maxValue) {
//         ShortProcessor sp = new ShortProcessor(w, h);
//         for (int i = 0; i < a.length; i++) {
//             double noise = (smUniform() + smUniform() + smUniform() + smUniform() - 2) * 12.0;
//             double v = Math.floor(a[i] + noise + 0.5);
//             sp.set(i, (int) Math.min(Math.max(v, 0), maxValue));
//         }
//         return sp;
//     }
//
//     public static void main(String[] args) throws Exception {
//         try { realMain(); } catch (Throwable t) { java.io.PrintWriter pw = new java.io.PrintWriter(new java.io.FileWriter("/home/claude/goldgen/exc.txt")); t.printStackTrace(pw); pw.println("LOG=" + IJ.getLog()); pw.close(); System.exit(2); }
//     }
//     static void realMain() throws Exception {
//         Thread wd = new Thread(() -> { try { Thread.sleep(60000); } catch (Exception e) {}
//             for (Map.Entry<Thread, StackTraceElement[]> e : Thread.getAllStackTraces().entrySet()) {
//                 System.err.println("THREAD " + e.getKey().getName());
//                 for (StackTraceElement el : e.getValue()) System.err.println("   " + el);
//             }
//             System.err.println("LOG=" + IJ.getLog()); System.exit(3); });
//         wd.setDaemon(true); wd.start();
//         line("// GENERATED by GoldGen.java (see the comment at the top of ImageJGoldenTests.swift) from ImageJ 1.54f");
//         line("// (github.com/imagej/ImageJ @ 5addb754, public domain). Do not edit by hand.");
//         line("// Hex strings: Float = 8 hex digits of the IEEE bit pattern; UInt16 = 4 hex digits; masks = '0'/'1' per pixel.");
//         line("// Points: \"x,y;x,y;...\" in ImageJ's getSelectionCoordinates order.");
//         line("");
//         line("enum ImageJGolden {");
//
//         Random rnd = new Random(20261208L);
//
//         // ---- A. RankFilters MEDIAN radius=1 on a 16-bit image (odd size, edges) ----
//         {
//             int w = 13, h = 9;
//             ShortProcessor sp = new ShortProcessor(w, h);
//             for (int i = 0; i < w * h; i++) sp.set(i, rnd.nextInt(1000));
//             sp.set(0, 65535); sp.set(w - 1, 0); sp.set(w * h - 1, 40000); // edge extremes
//             short[] in = ((short[]) sp.getPixels()).clone();
//             new RankFilters().rank(sp, 1, RankFilters.MEDIAN);
//             line("    static let medianWidth = " + w + ", medianHeight = " + h);
//             str("medianInput", hexShorts(in));
//             str("medianOutput", hexShorts((short[]) sp.getPixels()));
//         }
//
//         // ---- B. GaussianBlur.makeGaussianKernel ----
//         {
//             GaussianBlur gb = new GaussianBlur();
//             double[][] cases = { {0.3, 1000}, {0.8, 1000}, {1.0, 1000}, {2.0, 1000}, {2.5, 1000}, {7.3, 1000}, {20, 50}, {13, 40} };
//             line("    static let kernelCases: [(sigma: Double, accuracy: Double, maxRadius: Int, kernel: String, runningSum: String)] = [");
//             for (double[] c : cases) {
//                 float[][] k = gb.makeGaussianKernel(c[0], 0.0002, (int) c[1]);
//                 line("        (" + c[0] + ", 0.0002, " + (int) c[1] + ", \"" + hexFloats(k[0]) + "\", \"" + hexFloats(k[1]) + "\"),");
//             }
//             // accuracy 0.002 too (8-bit/RGB images; documents the difference)
//             float[][] k = gb.makeGaussianKernel(1.0, 0.002, 1000);
//             line("        (1.0, 0.002, 1000, \"" + hexFloats(k[0]) + "\", \"" + hexFloats(k[1]) + "\"),");
//             line("    ]");
//         }
//
//         // ---- C. GaussianBlur.blurGaussian on a float image (direct and downscaled paths) ----
//         {
//             int w = 41, h = 29;
//             float[] px = new float[w * h];
//             for (int i = 0; i < px.length; i++) px[i] = (float) (rnd.nextGaussian() * 50 + 100);
//             px[0] = 1000f; px[w * h - 1] = -500f;
//             line("    static let blurWidth = " + w + ", blurHeight = " + h);
//             str("blurInput", hexFloats(px));
//             double[][] sig = { {0.3, 0.3}, {0.8, 0.8}, {2.0, 3.5}, {9.5, 9.5}, {30, 12}, {0, 2.0} };
//             line("    static let blurCases: [(sigmaX: Double, sigmaY: Double, output: String)] = [");
//             for (double[] s : sig) {
//                 FloatProcessor fp = new FloatProcessor(w, h, px.clone());
//                 new GaussianBlur().blurGaussian(fp, s[0], s[1], 0.0002);
//                 line("        (" + s[0] + ", " + s[1] + ", \"" + hexFloats((float[]) fp.getPixels()) + "\"),");
//             }
//             line("    ]");
//         }
//
//         // ---- D. MaximumFinder via the "Find Maxima..." command (point selection, ROI) ----
//         {
//             int w = 40, h = 32;
//             float[] px = new float[w * h];
//             for (int i = 0; i < px.length; i++) px[i] = (float) (rnd.nextGaussian() * 10);
//             FloatProcessor fp = new FloatProcessor(w, h, px);
//             new GaussianBlur().blurGaussian(fp, 1.5, 1.5, 0.0002);
//             float[] p = (float[]) fp.getPixels();
//             for (int i = 0; i < p.length; i++) p[i] = Math.round(p[i] * 4f) / 4f; // quantize: ties and plateaus
//             for (int y = 10; y < 12; y++) for (int x = 20; x < 23; x++) p[y * w + x] = 9f; // a plateau
//             p[0] = 8f; p[1] = 8f; // an edge maximum pair
//             p[w * h - 1] = 7.5f;
//             line("    static let maximaWidth = " + w + ", maximaHeight = " + h);
//             str("maximaInput", hexFloats(p));
//             boolean[] rect = new boolean[w * h];
//             for (int y = 4; y < 19; y++) for (int x = 5; x < 25; x++) rect[y * w + x] = true;
//             boolean[] ell = ellipse(w, h, 3, 20, 9, 7);            // touches the left edge
//             boolean[] small = ellipse(w, h, 30, 6, 1.2, 1.2);       // a few pixels
//             boolean[] one = new boolean[w * h]; one[15 * w + 33] = true; // a single pixel
//             boolean[][] masks = { null, rect, ell, small, one };
//             String[] proms = { "0", "0.5", "2", "6.25" };
//             line("    static let maximaMasks: [String?] = [");
//             for (boolean[] m : masks) line(m == null ? "        nil," : "        \"" + hexMask(m) + "\",");
//             line("    ]");
//             line("    static let maximaCases: [(mask: Int, prominence: String, points: String)] = [");
//             for (int mi = 0; mi < masks.length; mi++) {
//                 Roi roi = masks[mi] == null ? null : maskToRoi(masks[mi], w, h);
//                 for (String pr : proms)
//                     line("        (" + mi + ", \"" + pr + "\", \"" + findMaximaViaCommand(fp, pr, roi) + "\"),");
//             }
//             line("    ]");
//         }
//
//         // ---- E. The auto-QC macro steps 3b-3e run in ImageJ's macro interpreter ----
//         int[][] pipelines = { {80, 64, 5}, {64, 48, 1}, {72, 56, 3} }; // width, height, pixel size in 0.01 µm
//         for (int pi = 0; pi < pipelines.length; pi++) {
//             int w = pipelines[pi][0], h = pipelines[pi][1];
//             double pixelSize = pipelines[pi][2] / 100.0;
//             ShortProcessor g = new ShortProcessor(w, h), r = new ShortProcessor(w, h);
//             double[] fr = new double[w * h], fg = new double[w * h];
//             for (int i = 0; i < w * h; i++) { fr[i] = 200 + rnd.nextGaussian() * 15; fg[i] = 300 + rnd.nextGaussian() * 15; }
//             for (int s = 0; s < 40; s++) {
//                 double cx = rnd.nextDouble() * w, cy = rnd.nextDouble() * h;
//                 double amp = 300 + rnd.nextDouble() * 2000, ratio = rnd.nextDouble() * 4;
//                 for (int y = 0; y < h; y++) for (int x = 0; x < w; x++) {
//                     double d2 = (x - cx) * (x - cx) + (y - cy) * (y - cy);
//                     double v = amp * Math.exp(-d2 / 4.0);
//                     fr[y * w + x] += v; fg[y * w + x] += v / Math.max(ratio, 0.05);
//                 }
//             }
//             for (int i = 0; i < w * h; i++) {
//                 r.set(i, (int) Math.max(0, Math.min(65535, Math.round(fr[i]))));
//                 g.set(i, (int) Math.max(0, Math.min(65535, Math.round(fg[i]))));
//             }
//             boolean[][] cells = {
//                 ellipse(w, h, w * 0.3, h * 0.4, w * 0.22, h * 0.3),
//                 ellipse(w, h, w * 0.75, h * 0.6, w * 0.2, h * 0.35),
//                 ellipse(w, h, 0, h * 0.85, w * 0.15, h * 0.2),            // touches two image borders
//                 ellipse(w, h, w * 0.55, h * 0.1, 1.1, 1.1),              // tiny
//             };
//             runPipeline("pipeline" + pi, g, r, w, h, pixelSize, cells, true);
//         }
//
//         synthetic("synthetic7", 7L, 4, 6, 192, 160, 0.1, 4095);
//         synthetic("synthetic42", 42L, 9, 5, 240, 200, 0.08, 4095);
//
//         // ---- F. The macro's number -> string conversion (Interpreter.toString via IJ.d2s(x, 4, 9)) ----
//         {
//             double[] xs = { 0.1, 0.5, 2, 12.3456789, 0.0123456, 345.67891, 1234567.891, 0.000012345, 9.99995, 0.125, 99999.99995, 3.0000001, 1e-7, 123456789.5 };
//             line("    static let macroNumberCases: [(value: UInt64, text: String)] = [");
//             for (double x : xs) {
//                 ij.macro.Interpreter interp = new ij.macro.Interpreter();
//                 recorded.clear();
//                 IJ.runMacro("x = parseFloat('" + Double.toString(x) + "'); call('GoldGen.record', '' + x);");
//                 String t = recorded.get(0);
//                 // sanity: same value as the double literal
//                 line("        (" + dbl(x) + ", \"" + t + "\"),");
//             }
//             line("    ]");
//         }
//
//         // ---- G. fdlibm (StrictMath) exp and log, the functions Odak ports for the kernel ----
//         {
//             double[] ex = { 0, -0.5, -2, -8, -18, -0.0234375, -1e-9, -30.5, -700, 0.3, 1.2, -0.693, -1.04 };
//             line("    static let strictExp: [(x: UInt64, y: UInt64)] = [");
//             for (double x : ex) line("        (" + dbl(x) + ", " + dbl(StrictMath.exp(x)) + "),");
//             for (int i = 0; i < 40; i++) { double x = -0.5 * i * i / 2.7 / 2.7; line("        (" + dbl(x) + ", " + dbl(StrictMath.exp(x)) + "),"); }
//             line("    ]");
//             double[] lx = { 0.0002, 0.002, 2.5, 1.0, 0.999999, 1.000001, 1e-300, 123456.789, 0.75 };
//             line("    static let strictLog: [(x: UInt64, y: UInt64)] = [");
//             for (double x : lx) line("        (" + dbl(x) + ", " + dbl(StrictMath.log(x)) + "),");
//             line("    ]");
//         }
//
//         line("}");
//         System.out.print(out);
//         System.exit(0);
//     }
// }

import XCTest
@testable import LIFAnalysis

/// Bit-exact comparisons with ImageJ 1.54f (values in ImageJGolden.swift; generator above).
final class ImageJGoldenTests: XCTestCase {
    // MARK: decoding

    static func floats(_ hex: String) -> [Float] {
        let u = Array(hex.utf8)
        return stride(from: 0, to: u.count, by: 8).map { i in
            Float(bitPattern: UInt32(String(decoding: u[i..<i + 8], as: UTF8.self), radix: 16)!)
        }
    }

    static func shorts(_ hex: String) -> [Float] {
        let u = Array(hex.utf8)
        return stride(from: 0, to: u.count, by: 4).map { i in
            Float(UInt16(String(decoding: u[i..<i + 4], as: UTF8.self), radix: 16)!)
        }
    }

    static func mask(_ bits: String, id: Int, width: Int, height: Int) -> CellMask {
        CellMask(id: id, width: width, height: height, bits: bits.utf8.map { $0 == UInt8(ascii: "1") })
    }

    static func points(_ s: String) -> [MaximumFinder.Point] {
        s.isEmpty ? [] : s.split(separator: ";").map { p in
            let c = p.split(separator: ",").map { Int($0)! }
            return MaximumFinder.Point(x: c[0], y: c[1])
        }
    }

    /// First differing index, for readable failures on large arrays.
    static func firstMismatch(_ a: [Float], _ b: [Float]) -> Int? {
        guard a.count == b.count else { return -1 }
        return zip(a, b).enumerated().first { $0.element.0.bitPattern != $0.element.1.bitPattern }?.offset
    }

    // MARK: building blocks

    func testFdLibmMatchesStrictMath() {
        for c in ImageJGolden.strictExp {
            XCTAssertEqual(FdLibm.exp(Double(bitPattern: c.x)).bitPattern, c.y, "exp(\(Double(bitPattern: c.x)))")
        }
        for c in ImageJGolden.strictLog {
            XCTAssertEqual(FdLibm.log(Double(bitPattern: c.x)).bitPattern, c.y, "log(\(Double(bitPattern: c.x)))")
        }
    }

    func testMacroNumberToStringMatchesInterpreter() {
        for c in ImageJGolden.macroNumberCases {
            XCTAssertEqual(MacroNumber.string(Double(bitPattern: c.value)), c.text, "\(Double(bitPattern: c.value))")
        }
    }

    func testMedianRadius1MatchesRankFilters() throws {
        let w = ImageJGolden.medianWidth, h = ImageJGolden.medianHeight
        let input = Image2D(width: w, height: h, pixels: Self.shorts(ImageJGolden.medianInput))
        let out = try XCTUnwrap(RankFilter.median(input, radius: 1))
        XCTAssertEqual(out.pixels, Self.shorts(ImageJGolden.medianOutput))
        // The general (sorting) path gives the same result as the 3×3 network.
        XCTAssertEqual(RankFilter.median(input, radius: 1.0000001)?.pixels, out.pixels)
    }

    func testGaussianKernelsMatchImageJ() {
        for c in ImageJGolden.kernelCases {
            let k = GaussianBlur.makeGaussianKernel(sigma: c.sigma, accuracy: c.accuracy, maxRadius: c.maxRadius)
            let expected = Self.floats(c.kernel), expectedSum = Self.floats(c.runningSum)
            XCTAssertNil(Self.firstMismatch(k.kernel, expected), "kernel σ=\(c.sigma) acc=\(c.accuracy) max=\(c.maxRadius)")
            XCTAssertNil(Self.firstMismatch(k.runningSum, expectedSum), "running sum σ=\(c.sigma)")
        }
    }

    func testGaussianBlurMatchesImageJ() {
        let w = ImageJGolden.blurWidth, h = ImageJGolden.blurHeight
        let input = Image2D(width: w, height: h, pixels: Self.floats(ImageJGolden.blurInput))
        for c in ImageJGolden.blurCases {
            var image = input
            XCTAssertTrue(GaussianBlur.blur(&image, sigmaX: c.sigmaX, sigmaY: c.sigmaY, accuracy: 0.0002))
            let expected = Self.floats(c.output)
            let bad = Self.firstMismatch(image.pixels, expected)
            XCTAssertNil(bad, "σ=(\(c.sigmaX), \(c.sigmaY)) first mismatch at \(bad ?? 0): "
                         + "\(bad.map { image.pixels[$0] } ?? 0) vs \(bad.map { expected[$0] } ?? 0)")
        }
    }

    func testFindMaximaMatchesImageJ() throws {
        let w = ImageJGolden.maximaWidth, h = ImageJGolden.maximaHeight
        let image = Image2D(width: w, height: h, pixels: Self.floats(ImageJGolden.maximaInput))
        for c in ImageJGolden.maximaCases {
            let roi = ImageJGolden.maximaMasks[c.mask].map { Self.mask($0, id: c.mask, width: w, height: h) }
            let found = try XCTUnwrap(MaximumFinder.findMaxima(image, prominence: Double(c.prominence)!, roi: roi))
            XCTAssertEqual(found, Self.points(c.points), "mask \(c.mask), prominence \(c.prominence)")
        }
    }

    // MARK: the whole macro (steps 3b–3e)

    struct Pipeline {
        let name: String
        let width, height: Int
        let pixelSize: Double
        let red, green: Image2D<Float>
        let cells: [CellMask]
        let dogStd: UInt64
        let results: [(mean: String, std: String, redMinimum: String, argument: String, spots: String)]
    }

    static func pipeline(_ i: Int) -> (Pipeline, medianRed: String, medianGreen: String, dog: String) {
        typealias G = ImageJGolden
        let p: (Int, Int, Double, String, String, [String], UInt64, [(mean: String, std: String, redMinimum: String,
                                                                    argument: String, spots: String)],
                String, String, String)
        switch i {
        case 0: p = (G.pipeline0Width, G.pipeline0Height, G.pipeline0PixelSize, G.pipeline0Red, G.pipeline0Green,
                     G.pipeline0Cells, G.pipeline0DoGStd, G.pipeline0Results, G.pipeline0MedianRed,
                     G.pipeline0MedianGreen, G.pipeline0DoG)
        case 1: p = (G.pipeline1Width, G.pipeline1Height, G.pipeline1PixelSize, G.pipeline1Red, G.pipeline1Green,
                     G.pipeline1Cells, G.pipeline1DoGStd, G.pipeline1Results, G.pipeline1MedianRed,
                     G.pipeline1MedianGreen, G.pipeline1DoG)
        default: p = (G.pipeline2Width, G.pipeline2Height, G.pipeline2PixelSize, G.pipeline2Red, G.pipeline2Green,
                      G.pipeline2Cells, G.pipeline2DoGStd, G.pipeline2Results, G.pipeline2MedianRed,
                      G.pipeline2MedianGreen, G.pipeline2DoG)
        }
        let (w, h) = (p.0, p.1)
        let cells = p.5.enumerated().map { mask($0.element, id: $0.offset + 1, width: w, height: h) }
        return (Pipeline(name: "pipeline\(i)", width: w, height: h, pixelSize: p.2,
                         red: Image2D(width: w, height: h, pixels: shorts(p.3)),
                         green: Image2D(width: w, height: h, pixels: shorts(p.4)),
                         cells: cells, dogStd: p.6, results: p.7), p.8, p.9, p.10)
    }

    func testIntermediateImagesMatchMacro() throws {
        for i in 0..<3 {
            let (p, medianRed, medianGreen, dogHex) = Self.pipeline(i)
            let mr = try XCTUnwrap(RankFilter.median(p.red))
            let mg = try XCTUnwrap(RankFilter.median(p.green))
            XCTAssertEqual(mr.pixels, Self.shorts(medianRed), "\(p.name) median red")
            XCTAssertEqual(mg.pixels, Self.shorts(medianGreen), "\(p.name) median green")
            let dog = try XCTUnwrap(Puncta.differenceOfGaussians(mr, pixelSizeMicrons: p.pixelSize, spotSizeMicrons: 0.1))
            let expected = Self.floats(dogHex)
            let bad = Self.firstMismatch(dog.pixels, expected)
            XCTAssertNil(bad, "\(p.name) DoG first mismatch at \(bad ?? 0)")
            XCTAssertEqual(IJStatistics(dog).standardDeviation.bitPattern, p.dogStd, "\(p.name) DoG SD")
        }
    }

    func testDetectMatchesMacroOnReferenceImages() {
        for i in 0..<3 {
            let p = Self.pipeline(i).0
            Self.assertMatchesMacro(red: p.red, green: p.green, cells: p.cells, pixelSize: p.pixelSize,
                                    dogStd: p.dogStd, results: p.results, name: p.name)
        }
    }

    func testSyntheticFixturesMatchJavaPortAndMacro() {
        typealias G = ImageJGolden
        let cases: [(SyntheticLC3.Fixture, String, UInt64, UInt64, UInt64, [(mean: String, std: String, redMinimum: String, argument: String, spots: String)])] = [
            (SyntheticLC3.make(seed: 7, cells: 4, spots: 6, width: 192, height: 160, pixelSizeMicrons: 0.1),
             G.synthetic7Truth, G.synthetic7InputHash, G.synthetic7DoGHash, G.synthetic7DoGStd, G.synthetic7Results),
            (SyntheticLC3.make(seed: 42, cells: 9, spots: 5, width: 240, height: 200, pixelSizeMicrons: 0.08),
             G.synthetic42Truth, G.synthetic42InputHash, G.synthetic42DoGHash, G.synthetic42DoGStd, G.synthetic42Results),
        ]
        for (f, truth, inputHash, dogHash, dogStd, results) in cases {
            // The Swift generator and its Java port produce the same fixture.
            let t = f.spots.map { "\($0.x),\($0.y),\($0.cell),\($0.expected.rawValue);" }.joined()
            XCTAssertEqual(t, truth)
            XCTAssertEqual(Self.fnv([f.red.pixels, f.green.pixels].map { $0.map { UInt64(UInt16($0)) } }), inputHash)
            if let mr = RankFilter.median(f.red),
               let dog = Puncta.differenceOfGaussians(mr, pixelSizeMicrons: f.pixelSizeMicrons, spotSizeMicrons: 0.1) {
                XCTAssertEqual(Self.fnv([dog.pixels.map { UInt64($0.bitPattern) }]), dogHash, "synthetic DoG")
            }
            Self.assertMatchesMacro(red: f.red, green: f.green, cells: f.cells, pixelSize: f.pixelSizeMicrons,
                                    dogStd: dogStd, results: results, name: "synthetic")
        }
    }

    static func fnv(_ arrays: [[UInt64]]) -> UInt64 {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for a in arrays { for v in a { h ^= v; h = h &* 0x0000_0100_0000_01b3 } }
        return h
    }

    static func assertMatchesMacro(red: Image2D<Float>, green: Image2D<Float>, cells: [CellMask], pixelSize: Double,
                                   dogStd: UInt64,
                                   results: [(mean: String, std: String, redMinimum: String, argument: String, spots: String)],
                                   name: String, file: StaticString = #filePath, line: UInt = #line) {
        let d = Puncta.detect(red: red, green: green, cells: cells, pixelSizeMicrons: pixelSize, z: 3,
                              parameters: PunctaParameters(), isCancelled: { false })
        XCTAssertFalse(d.wasCancelled, file: file, line: line)
        XCTAssertEqual(d.dogStandardDeviation.bitPattern, dogStd, "\(name) DoG SD", file: file, line: line)
        XCTAssertEqual(results.count, cells.count, file: file, line: line)
        for (cell, r) in zip(cells, results) {
            let stats = d.redStatisticsByCell[cell.id]
            XCTAssertEqual(stats.map { MacroNumber.fixed($0.mean, decimals: 9) }, r.mean, "\(name) cell \(cell.id) mean",
                           file: file, line: line)
            XCTAssertEqual(stats.map { MacroNumber.fixed($0.standardDeviation, decimals: 9) }, r.std,
                           "\(name) cell \(cell.id) SD", file: file, line: line)
            XCTAssertEqual(stats.map { MacroNumber.fixed(Puncta.redMinimum($0, parameters: PunctaParameters()), decimals: 9) },
                           r.redMinimum, "\(name) cell \(cell.id) redMinimum", file: file, line: line)
            XCTAssertEqual("prominence=" + MacroNumber.string(2 * d.dogStandardDeviation) + " output=[Point Selection]",
                           r.argument, file: file, line: line)
            XCTAssertEqual(d.prominence, Double(r.argument.split(separator: "=")[1].split(separator: " ")[0]),
                           file: file, line: line)
            let ours = d.spots.filter { $0.cell == cell.id }
                .map { "\($0.x),\($0.y),\(Int($0.red)),\(Int($0.green)),\($0.cls.rawValue)" }.joined(separator: ";")
            XCTAssertEqual(ours, r.spots, "\(name) cell \(cell.id) spots", file: file, line: line)
        }
        XCTAssertTrue(d.spots.allSatisfy { $0.z == 3 }, file: file, line: line)
    }
}
