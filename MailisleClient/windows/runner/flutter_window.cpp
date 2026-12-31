#include "flutter_window.h"

#include <flutter/standard_method_codec.h>

#include <cwchar>
#include <optional>
#include <string>

#include "flutter/generated_plugin_registrant.h"
#include "resource.h"

namespace {
constexpr UINT kTrayIconMessage = WM_APP + 1;
constexpr UINT kTrayIconId = 1;
constexpr UINT_PTR kMenuOpenId = 1001;
constexpr UINT_PTR kMenuQuitId = 1002;

bool IsChineseUserLocale() {
  wchar_t locale_name[LOCALE_NAME_MAX_LENGTH] = {};
  if (GetUserDefaultLocaleName(locale_name, LOCALE_NAME_MAX_LENGTH) > 0) {
    return wcsncmp(locale_name, L"zh", 2) == 0;
  }
  return false;
}
}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() { RemoveTrayIcon(); }

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  RegisterDesktopNotificationChannel();
  file_drop_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          "ac.answer.mailisle/file_drop",
          &flutter::StandardMethodCodec::GetInstance());
  DragAcceptFiles(GetHandle(), TRUE);
  SetupTrayIcon();
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  RemoveTrayIcon();
  file_drop_channel_.reset();
  notification_channel_.reset();
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

void FlutterWindow::SetupTrayIcon() {
  HWND hwnd = GetHandle();
  if (!hwnd || tray_added_) {
    return;
  }
  tray_icon_ = static_cast<HICON>(LoadImageW(
      GetModuleHandle(nullptr), MAKEINTRESOURCEW(IDI_APP_ICON), IMAGE_ICON,
      GetSystemMetrics(SM_CXSMICON), GetSystemMetrics(SM_CYSMICON),
      LR_DEFAULTCOLOR));

  ZeroMemory(&tray_icon_data_, sizeof(tray_icon_data_));
  tray_icon_data_.cbSize = sizeof(NOTIFYICONDATAW);
  tray_icon_data_.hWnd = hwnd;
  tray_icon_data_.uID = kTrayIconId;
  tray_icon_data_.uFlags = NIF_ICON | NIF_MESSAGE | NIF_TIP;
  tray_icon_data_.uCallbackMessage = kTrayIconMessage;
  tray_icon_data_.hIcon =
      tray_icon_ ? tray_icon_ : LoadIcon(nullptr, IDI_APPLICATION);
  wcsncpy_s(tray_icon_data_.szTip,
            IsChineseUserLocale() ? L"\x4FE1\x5C7F MailIsle" : L"MailIsle",
            _TRUNCATE);

  tray_added_ = Shell_NotifyIconW(NIM_ADD, &tray_icon_data_) == TRUE;
}

void FlutterWindow::RemoveTrayIcon() {
  if (tray_added_) {
    Shell_NotifyIconW(NIM_DELETE, &tray_icon_data_);
    tray_added_ = false;
  }
  if (tray_icon_) {
    DestroyIcon(tray_icon_);
    tray_icon_ = nullptr;
  }
}

void FlutterWindow::UpdateTrayTooltip(int unread_count) {
  if (!tray_added_) {
    return;
  }
  std::wstring tip;
  if (unread_count > 0) {
    if (IsChineseUserLocale()) {
      tip = L"\x4FE1\x5C7F MailIsle (" + std::to_wstring(unread_count) +
            L" \x5C01\x672A\x8BFB)";
    } else {
      tip = L"MailIsle (" + std::to_wstring(unread_count) + L" unread)";
    }
  } else {
    tip = IsChineseUserLocale() ? L"\x4FE1\x5C7F MailIsle" : L"MailIsle";
  }
  wcsncpy_s(tray_icon_data_.szTip, tip.c_str(), _TRUNCATE);
  tray_icon_data_.uFlags = NIF_TIP;
  Shell_NotifyIconW(NIM_MODIFY, &tray_icon_data_);
}

void FlutterWindow::RestoreFromTray() {
  HWND hwnd = GetHandle();
  if (!hwnd) {
    return;
  }
  ShowWindow(hwnd, SW_SHOW);
  if (IsIconic(hwnd)) {
    ShowWindow(hwnd, SW_RESTORE);
  }
  SetForegroundWindow(hwnd);
}

void FlutterWindow::ShowTrayContextMenu() {
  HWND hwnd = GetHandle();
  if (!hwnd) {
    return;
  }
  HMENU menu = CreatePopupMenu();
  if (!menu) {
    return;
  }
  const bool zh = IsChineseUserLocale();
  AppendMenuW(menu, MF_STRING, kMenuOpenId,
              zh ? L"\x6253\x5F00\x4FE1\x5C7F MailIsle" : L"Open MailIsle");
  AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  AppendMenuW(menu, MF_STRING, kMenuQuitId,
              zh ? L"\x9000\x51FA\x4FE1\x5C7F" : L"Quit MailIsle");

  POINT pt;
  GetCursorPos(&pt);
  SetForegroundWindow(hwnd);
  UINT cmd = static_cast<UINT>(TrackPopupMenu(
      menu, TPM_RETURNCMD | TPM_NONOTIFY | TPM_RIGHTBUTTON, pt.x, pt.y, 0,
      hwnd, nullptr));
  DestroyMenu(menu);

  if (cmd == kMenuOpenId) {
    RestoreFromTray();
  } else if (cmd == kMenuQuitId) {
    exiting_ = true;
    DestroyWindow(hwnd);
  }
}

void FlutterWindow::RegisterDesktopNotificationChannel() {
  notification_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          "ac.answer.mailisle/desktop_notifications",
          &flutter::StandardMethodCodec::GetInstance());
  notification_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() == "setBadge") {
          int count = 0;
          if (const auto* args =
                  std::get_if<flutter::EncodableMap>(call.arguments())) {
            auto it = args->find(flutter::EncodableValue("count"));
            if (it != args->end()) {
              if (const auto* val = std::get_if<int32_t>(&it->second)) {
                count = *val;
              } else if (const auto* val64 =
                             std::get_if<int64_t>(&it->second)) {
                count = static_cast<int>(*val64);
              }
            }
          }
          UpdateTrayTooltip(count > 0 ? count : 0);
          result->Success(flutter::EncodableValue(true));
        } else {
          result->NotImplemented();
        }
      });
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
    case WM_DROPFILES: {
      HDROP hdrop = reinterpret_cast<HDROP>(wparam);
      UINT count = DragQueryFileW(hdrop, 0xFFFFFFFF, nullptr, 0);
      flutter::EncodableList paths;
      for (UINT i = 0; i < count; ++i) {
        UINT len = DragQueryFileW(hdrop, i, nullptr, 0);
        if (len == 0) continue;
        std::wstring wide(len + 1, L'\0');
        if (DragQueryFileW(hdrop, i, wide.data(), len + 1) > 0) {
          wide.resize(len);
          int utf8_len = WideCharToMultiByte(
              CP_UTF8, 0, wide.c_str(), static_cast<int>(wide.size()), nullptr,
              0, nullptr, nullptr);
          if (utf8_len > 0) {
            std::string utf8(utf8_len, '\0');
            WideCharToMultiByte(CP_UTF8, 0, wide.c_str(),
                                static_cast<int>(wide.size()), utf8.data(),
                                utf8_len, nullptr, nullptr);
            paths.emplace_back(utf8);
          }
        }
      }
      DragFinish(hdrop);
      if (!paths.empty() && file_drop_channel_) {
        file_drop_channel_->InvokeMethod(
            "filesDropped",
            std::make_unique<flutter::EncodableValue>(std::move(paths)));
      }
      return 0;
    }
    case kTrayIconMessage:
      if (LOWORD(lparam) == WM_LBUTTONUP ||
          LOWORD(lparam) == WM_LBUTTONDBLCLK) {
        RestoreFromTray();
        return 0;
      } else if (LOWORD(lparam) == WM_RBUTTONUP ||
                 LOWORD(lparam) == WM_CONTEXTMENU) {
        ShowTrayContextMenu();
        return 0;
      }
      break;
    case WM_CLOSE:
      if (tray_added_ && !exiting_) {
        ShowWindow(hwnd, SW_HIDE);
        return 0;
      }
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
