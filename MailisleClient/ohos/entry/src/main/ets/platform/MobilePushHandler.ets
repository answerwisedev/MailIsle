import { BusinessError } from '@kit.BasicServicesKit';
import { pushService } from '@kit.PushKit';
import { notificationManager } from '@kit.NotificationKit';
import { common } from '@kit.AbilityKit';
import MethodCall from '@ohos/flutter_ohos/src/main/ets/plugin/common/MethodCall';
import { MethodCallHandler, MethodResult } from '@ohos/flutter_ohos/src/main/ets/plugin/common/MethodChannel';

export class MobilePushHandler implements MethodCallHandler {
  private readonly context: common.UIAbilityContext;

  constructor(context: common.UIAbilityContext) {
    this.context = context;
  }

  onMethodCall(call: MethodCall, result: MethodResult): void {
    if (call.method !== 'token') {
      result.notImplemented();
      return;
    }
    this.fetchToken(result);
  }

  private async fetchToken(result: MethodResult): Promise<void> {
    try {
      const enabled = await notificationManager.isNotificationEnabled();
      if (!enabled) {
        try {
          await notificationManager.requestEnableNotification(this.context);
        } catch (err) {
          const code = (err as BusinessError).code;
          // 1600004 = user denied notification permission
          if (code === 1600004) {
            result.success(null);
            return;
          }
        }
      }
      const token = await pushService.getToken();
      result.success(token && token.length > 0 ? token : null);
    } catch (error) {
      const err = error as BusinessError;
      // Gracefully return unavailable when AGC client_id or push profile is not yet configured.
      result.error('unavailable', err.message ?? 'HarmonyOS Push Kit 暂不可用（请检查 AGC 推送配置）', err.code);
    }
  }
}
