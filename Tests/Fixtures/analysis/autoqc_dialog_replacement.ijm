// [odak validation] Lines 41-56 of the original (the Dialog block) are replaced by these fixed assignments.
// The values come from the driver's argument as text and are parsed as Dialog.getNumber parses typed text.
odakArgs = split(getArgument(), ",");
doBatch = false;
grnCh = parseFloat(odakArgs[0]);
redCh = parseFloat(odakArgs[1]);
spotSize = parseFloat(odakArgs[2]);
peakNstd = parseFloat(odakArgs[3]);
redMinimumSD = parseFloat(odakArgs[4]);
rThresh = parseFloat(odakArgs[5]);
