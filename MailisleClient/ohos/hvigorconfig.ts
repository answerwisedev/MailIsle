import { injectNativeModules } from 'flutter-hvigor-plugin';
import { flutterProjectPath } from './flutter-project';

injectNativeModules(__dirname, flutterProjectPath());
