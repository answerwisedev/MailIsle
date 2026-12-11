import Flutter
import UIKit
import UserNotifications

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var tokenReply: FlutterResult?
  private var registrationID = UUID()

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    guard Bundle.main.object(forInfoDictionaryKey: "MailIsleMobilePush") as? String == "YES" else {
      return
    }
    let channel = FlutterMethodChannel(
      name: "ac.answer.mailisle/mobile_push", binaryMessenger: engineBridge.applicationRegistrar.messenger())
    channel.setMethodCallHandler { [weak self] call, reply in
      guard call.method == "token", let self else {
        reply(FlutterMethodNotImplemented)
        return
      }
      self.requestToken(reply)
    }
  }

  private func requestToken(_ reply: @escaping FlutterResult) {
    guard tokenReply == nil else {
      reply(FlutterError(code: "busy", message: "Registration already in progress", details: nil))
      return
    }
    tokenReply = reply
    let registration = UUID()
    registrationID = registration
    DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
      guard let self, self.registrationID == registration else { return }
      self.completeRegistration(
        FlutterError(code: "unavailable", message: "APNs registration timed out", details: nil))
    }
    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound]) {
      granted, error in
      DispatchQueue.main.async {
        guard self.registrationID == registration, self.tokenReply != nil else { return }
        if granted {
          UIApplication.shared.registerForRemoteNotifications()
        } else if error != nil {
          self.completeRegistration(
            FlutterError(code: "unavailable", message: "APNs registration is unavailable", details: nil))
        } else {
          self.completeRegistration(nil)
        }
      }
    }
  }

  override func application(
    _ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
  ) {
    super.application(application, didRegisterForRemoteNotificationsWithDeviceToken: deviceToken)
    completeRegistration(deviceToken.map { String(format: "%02x", $0) }.joined())
  }

  override func application(
    _ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error
  ) {
    super.application(application, didFailToRegisterForRemoteNotificationsWithError: error)
    completeRegistration(
      FlutterError(code: "unavailable", message: "APNs registration is unavailable", details: nil))
  }

  private func completeRegistration(_ value: Any?) {
    let reply = tokenReply
    tokenReply = nil
    reply?(value)
  }
}
