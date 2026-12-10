import { appTasks } from '@ohos/hvigor-ohos-plugin';
import { flutterHvigorPlugin } from 'flutter-hvigor-plugin';
import { flutterProjectPath } from './flutter-project';

export default {
  system: appTasks,
  plugins: [flutterHvigorPlugin(flutterProjectPath())],
};
