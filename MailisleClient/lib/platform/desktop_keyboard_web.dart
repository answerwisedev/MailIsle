import 'package:flutter/foundation.dart';

@visibleForTesting
bool? debugNativeControlOrMetaOverride;

@visibleForTesting
bool? debugNativeAltOverride;

bool isNativeControlOrMetaPressed() =>
    debugNativeControlOrMetaOverride ?? false;

bool isNativeAltPressed() => debugNativeAltOverride ?? false;
