
import { FlutterAbility, FlutterEngine } from '@ohos/flutter_ohos';
import { GeneratedPluginRegistrant } from '../plugins/GeneratedPluginRegistrant';
import MethodChannel from '@ohos/flutter_ohos/src/main/ets/plugin/common/MethodChannel';
import { SessionTokenHandler } from '../platform/SessionTokenHandler';
import { MobilePushHandler } from '../platform/MobilePushHandler';

export default class EntryAbility extends FlutterAbility {
  configureFlutterEngine(flutterEngine: FlutterEngine) {
    super.configureFlutterEngine(flutterEngine);
    GeneratedPluginRegistrant.registerWith(flutterEngine);
    const channel = new MethodChannel(flutterEngine.getDartExecutor(), 'hm.answer.mailisle/session_tokens');
    channel.setMethodCallHandler(new SessionTokenHandler());
    const pushChannel = new MethodChannel(flutterEngine.getDartExecutor(), 'ac.answer.mailisle/mobile_push');
    pushChannel.setMethodCallHandler(new MobilePushHandler(this.context));
  }
}
