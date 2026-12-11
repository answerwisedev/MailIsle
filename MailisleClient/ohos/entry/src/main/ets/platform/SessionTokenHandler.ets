import { BusinessError } from '@kit.BasicServicesKit';
import { asset } from '@kit.AssetStoreKit';
import { util } from '@kit.ArkTS';
import MethodCall from '@ohos/flutter_ohos/src/main/ets/plugin/common/MethodCall';
import { MethodCallHandler, MethodResult } from '@ohos/flutter_ohos/src/main/ets/plugin/common/MethodChannel';

export class SessionTokenHandler implements MethodCallHandler {
  onMethodCall(call: MethodCall, result: MethodResult): void {
    if (call.method !== 'read' && call.method !== 'write') {
      result.notImplemented();
      return;
    }
    this.handle(call, result);
  }

  private async handle(call: MethodCall, result: MethodResult): Promise<void> {
    try {
      const key = call.argument('key') as string;
      const encoder = new util.TextEncoder();
      const attributes: asset.AssetMap = new Map();
      attributes.set(asset.Tag.ALIAS, encoder.encodeInto(key));
      if (call.method === 'read') {
        attributes.set(asset.Tag.RETURN_TYPE, asset.ReturnType.ALL);
        const rows = await asset.query(attributes);
        const secret = rows[0]?.get(asset.Tag.SECRET) as Uint8Array | undefined;
        result.success(secret === undefined ? null : util.TextDecoder.create().decodeToString(secret));
        return;
      }

      const token = call.argument('token') as string | null;
      if (token === null) {
        await asset.remove(attributes);
      } else {
        attributes.set(asset.Tag.SECRET, encoder.encodeInto(token));
        attributes.set(asset.Tag.ACCESSIBILITY, asset.Accessibility.DEVICE_UNLOCKED);
        attributes.set(asset.Tag.CONFLICT_RESOLUTION, asset.ConflictResolution.OVERWRITE);
        await asset.add(attributes);
      }
      result.success(null);
    } catch (error) {
      const code = (error as BusinessError).code;
      if (code === asset.ErrorCode.NOT_FOUND) {
        result.success(null);
      } else {
        result.error('ASSET_STORE', '无法访问系统安全存储', code);
      }
    }
  }
}
