import Flutter
import UIKit
import UniformTypeIdentifiers
import UserNotifications

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate, UIDocumentPickerDelegate,
  UIAdaptivePresentationControllerDelegate
{
  private var tokenReply: FlutterResult?
  private var filePickerReply: FlutterResult?
  private var registrationID = UUID()

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    let filePickerChannel = FlutterMethodChannel(
      name: "ac.answer.mailisle/ios_file_picker",
      binaryMessenger: engineBridge.applicationRegistrar.messenger()
    )
    filePickerChannel.setMethodCallHandler { [weak self] call, reply in
      guard call.method == "pickFiles", let self else {
        reply(FlutterMethodNotImplemented)
        return
      }
      self.presentFilePicker(reply)
    }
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

  private func presentFilePicker(_ reply: @escaping FlutterResult) {
    DispatchQueue.main.async { [weak self] in
      guard let self else {
        reply([String]())
        return
      }
      if self.filePickerReply != nil {
        reply(FlutterError(code: "busy", message: "File picker is already open", details: nil))
        return
      }
      guard let presenter = self.topViewController() else {
        reply(FlutterError(code: "unavailable", message: "No active view controller available", details: nil))
        return
      }
      self.filePickerReply = reply
      let picker = UIDocumentPickerViewController(
        forOpeningContentTypes: [.item],
        asCopy: true
      )
      picker.allowsMultipleSelection = true
      picker.delegate = self
      picker.presentationController?.delegate = self
      presenter.present(picker, animated: true, completion: nil)
    }
  }

  private func topViewController() -> UIViewController? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let activeScene =
      scenes.first(where: { $0.activationState == .foregroundActive })
      ?? scenes.first(where: { $0.activationState == .foregroundInactive })
      ?? scenes.first
    let window = activeScene?.windows.first(where: { $0.isKeyWindow }) ?? activeScene?.windows.first
    var current = window?.rootViewController
    while let presented = current?.presentedViewController {
      current = presented
    }
    return current
  }

  private func completeFilePicker(_ value: Any?) {
    let reply = filePickerReply
    filePickerReply = nil
    reply?(value)
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    completeFilePicker(urls.map { $0.path })
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    completeFilePicker([String]())
  }

  func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
    completeFilePicker([String]())
  }
}
