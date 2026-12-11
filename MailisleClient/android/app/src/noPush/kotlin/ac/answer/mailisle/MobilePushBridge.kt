package ac.answer.mailisle

import io.flutter.plugin.common.BinaryMessenger

@Suppress("UNUSED_PARAMETER")
internal class MobilePushBridge(activity: MainActivity, messenger: BinaryMessenger) {
    fun permissionResult(code: Int, grants: IntArray) = Unit
}
