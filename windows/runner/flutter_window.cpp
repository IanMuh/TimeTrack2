#include "flutter_window.h"

#include <optional>

#include <shellapi.h>

#include "flutter/generated_plugin_registrant.h"
#include "resource.h"

namespace {

// 托盘回调消息（WM_APP 区段：应用自定义，不与系统消息冲突）。
constexpr UINT kTrayCallbackMessage = WM_APP + 1;

// 托盘菜单命令 ID（TrackPopupMenu 返回值；与 resource.h 解耦——仅本地使用，
// 不进资源编译器）。
constexpr int kTrayCmdShow = 1;
constexpr int kTrayCmdTogglePause = 2;
constexpr int kTrayCmdExit = 3;

// UTF-8 (Dart/EncodableValue) → UTF-16 (Win32)。
std::wstring Utf8ToWide(const std::string& utf8) {
  if (utf8.empty()) {
    return std::wstring();
  }
  const int size_needed = MultiByteToWideChar(
      CP_UTF8, MB_ERR_INVALID_CHARS, utf8.c_str(),
      static_cast<int>(utf8.size()), nullptr, 0);
  if (size_needed <= 0) {
    return std::wstring();
  }
  std::wstring wide(static_cast<size_t>(size_needed), L'\0');
  MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, utf8.c_str(),
                      static_cast<int>(utf8.size()), &wide[0], size_needed);
  return wide;
}

}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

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
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  // ---- 托盘通道装配（批次 6）----
  taskbar_created_msg_ = RegisterWindowMessage(L"TaskbarCreated");
  tray_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          "timetrack/platform/tray",
          &flutter::StandardMethodCodec::GetInstance());
  tray_channel_->SetMethodCallHandler(
      [this](const auto& call, auto result) {
        if (call.method_name() == "configure") {
          const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
          if (args != nullptr) {
            if (const auto mode = args->find(flutter::EncodableValue("mode"));
                mode != args->end()) {
              const auto* s = std::get_if<std::string>(&mode->second);
              if (s != nullptr) {
                close_mode_ = Utf8ToWide(*s);
              }
            }
            if (const auto rec = args->find(flutter::EncodableValue("recording"));
                rec != args->end()) {
              if (const auto* b = std::get_if<bool>(&rec->second)) {
                recording_ = *b;
              }
            }
            if (const auto paused = args->find(flutter::EncodableValue("paused"));
                paused != args->end()) {
              if (const auto* b = std::get_if<bool>(&paused->second)) {
                tracking_paused_ = *b;
              }
            }
            if (const auto act = args->find(flutter::EncodableValue("activity"));
                act != args->end()) {
              if (const auto* s = std::get_if<std::string>(&act->second)) {
                activity_name_ = Utf8ToWide(*s);
              }
            }
            // 用户可见文案（铁律 6）：Dart 侧 ARB 本地化后下发，原生不硬编码。
            const auto set_text = [&args](const char* key,
                                          std::wstring* target) {
              const auto it = args->find(flutter::EncodableValue(key));
              if (it != args->end()) {
                if (const auto* s = std::get_if<std::string>(&it->second)) {
                  *target = Utf8ToWide(*s);
                }
              }
            };
            set_text("tipRecording", &tip_recording_prefix_);
            set_text("tipPaused", &tip_paused_);
            set_text("tipIdle", &tip_idle_);
            set_text("menuShow", &menu_show_);
            set_text("menuPause", &menu_pause_);
            set_text("menuResume", &menu_resume_);
            set_text("menuExit", &menu_exit_);
          }
          EnsureTrayIcon();
          UpdateTrayTip();
          result->Success();
        } else if (call.method_name() == "hideToTray") {
          // ask 模式对话框选择"最小化"后的落点（native 不在 WM_CLOSE 里先
          // 隐藏——那会让 Dart 弹的对话框渲染在隐藏窗口内不可见）。
          ShowWindow(GetHandle(), SW_HIDE);
          result->Success();
        } else if (call.method_name() == "exitApp") {
          // ask 模式对话框选择"退出"：直接走正常销毁路径（OnDestroy 清理
          // 托盘/通道）。不回发 WM_CLOSE——close_mode_ 仍为 ask 时会再触发
          // 一次关闭对话框。
          //
          // **不可在此同步 DestroyWindow**：DestroyWindow → WM_DESTROY →
          // OnDestroy 会置空 tray_channel_/flutter_controller_，即正在执行
          // 本 lambda 的 MethodChannel 对象及其宿主引擎，随后 result->Success()
          // 还要通过已销毁引擎的 messenger 回包 —— use-after-free。
          // 先回执，再把销毁推迟到消息循环之后。
          result->Success();
          // 先置 exit 再投递 WM_CLOSE：ask 模式下 WM_CLOSE 会再次
          // InvokeMethod("onCloseToTray")，把用户已做出的退出选择变成再次弹框。
          close_mode_ = L"exit";
          ::PostMessage(GetHandle(), WM_CLOSE, 0, 0);
          return;
        } else {
          result->NotImplemented();
        }
      });

  flutter_controller_->engine()->SetNextFrameCallback([this]() {
    Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  RemoveTrayIcon();
  tray_channel_ = nullptr;
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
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
      // OnDestroy 已把 flutter_controller_ 置空；WM_FONTCHANGE 是广播消息
      // （其它进程 SendMessageTimeout(HWND_BROADCAST) 即可触发），销毁后仍可能
      // 到达 —— 必须判空，否则空指针崩溃。
      if (flutter_controller_ && flutter_controller_->engine()) {
        flutter_controller_->engine()->ReloadSystemFonts();
      }
      break;

    // ---- 托盘（批次 6）----

    case WM_CLOSE:
      // 关窗拦截（批次 6）：exit 走正常销毁退出；minimize 静默隐藏；
      // ask 保持窗口可见并通知 Dart 弹首次选择对话框——选择结果经
      // hideToTray / exitApp 通道方法回传（此前"先隐藏再通知"会让对话框
      // 渲染在隐藏窗口内不可见，偏好永远无法建立）。返回非零表示已处理。
      if (close_mode_ == L"exit") {
        DestroyWindow(hwnd);
        return 0;
      }
      if (close_mode_ == L"minimize") {
        ShowWindow(hwnd, SW_HIDE);
        return 0;
      }
      if (tray_channel_) {
        tray_channel_->InvokeMethod("onCloseToTray", nullptr);
      }
      return 0;

    case kTrayCallbackMessage:
      return OnTrayNotify(lparam);

    default:
      // explorer 重启后任务栏重建：重加托盘图标。
      if (taskbar_created_msg_ != 0 && message == taskbar_created_msg_) {
        tray_added_ = false;
        EnsureTrayIcon();
        UpdateTrayTip();
      }
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}

void FlutterWindow::EnsureTrayIcon() {
  if (tray_added_) {
    return;
  }
  ZeroMemory(&tray_, sizeof(tray_));
  tray_.cbSize = sizeof(tray_);
  tray_.hWnd = GetHandle();
  tray_.uID = 1;
  tray_.uFlags = NIF_ICON | NIF_MESSAGE | NIF_TIP;
  tray_.uCallbackMessage = kTrayCallbackMessage;
  tray_.hIcon = LoadIcon(GetModuleHandle(nullptr),
                         MAKEINTRESOURCE(IDI_APP_ICON));
  lstrcpynW(tray_.szTip, L"TimeTrack2", ARRAYSIZE(tray_.szTip));
  if (Shell_NotifyIcon(NIM_ADD, &tray_)) {
    tray_added_ = true;
  }
}

void FlutterWindow::UpdateTrayTip() {
  if (!tray_added_) {
    return;
  }
  std::wstring tip;
  if (recording_) {
    tip = tip_recording_prefix_ + activity_name_;
  } else if (tracking_paused_) {
    tip = tip_paused_;
  } else {
    tip = tip_idle_;
  }
  tray_.uFlags = NIF_TIP;
  lstrcpynW(tray_.szTip, tip.c_str(), ARRAYSIZE(tray_.szTip));
  Shell_NotifyIcon(NIM_MODIFY, &tray_);
}

void FlutterWindow::RemoveTrayIcon() {
  if (tray_added_) {
    Shell_NotifyIcon(NIM_DELETE, &tray_);
    tray_added_ = false;
  }
}

void FlutterWindow::ShowMainWindow() {
  ShowWindow(GetHandle(), SW_RESTORE);
  SetForegroundWindow(GetHandle());
}

LRESULT FlutterWindow::OnTrayNotify(LPARAM lparam) {
  const UINT msg = LOWORD(lparam);
  if (msg == WM_LBUTTONUP) {
    // 左键：唤起主窗口。
    ShowMainWindow();
    if (tray_channel_) {
      tray_channel_->InvokeMethod("trayCommand",
                                  std::make_unique<flutter::EncodableValue>(
                                      std::string("show")));
    }
    return 0;
  }
  if (msg == WM_RBUTTONUP) {
    ShowTrayMenu();
    return 0;
  }
  return 0;
}

void FlutterWindow::ShowTrayMenu() {
  HWND hwnd = GetHandle();
  // TrackPopupMenu 前必须前置窗口，否则菜单不会随点击外区域消失。
  SetForegroundWindow(hwnd);

  HMENU menu = CreatePopupMenu();
  AppendMenuW(menu, MF_STRING, kTrayCmdShow, menu_show_.c_str());
  AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  AppendMenuW(menu, MF_STRING, kTrayCmdTogglePause,
              (tracking_paused_ ? menu_resume_ : menu_pause_).c_str());
  AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  AppendMenuW(menu, MF_STRING, kTrayCmdExit, menu_exit_.c_str());

  POINT point;
  GetCursorPos(&point);
  const int cmd = TrackPopupMenu(menu, TPM_RETURNCMD | TPM_NONOTIFY | TPM_RIGHTBUTTON,
                                 point.x, point.y, 0, hwnd, nullptr);
  DestroyMenu(menu);
  // 防菜单残留的第二次幽灵 WM_CONTEXTMENU（Win32 经典 quirk）。
  PostMessage(hwnd, WM_NULL, 0, 0);

  switch (cmd) {
    case kTrayCmdShow:
      ShowMainWindow();
      break;
    case kTrayCmdTogglePause:
      // 状态翻转由 Dart 侧执行后经 configure 推回（菜单文案随之更新）。
      if (tray_channel_) {
        tray_channel_->InvokeMethod("trayCommand",
                                    std::make_unique<flutter::EncodableValue>(
                                        std::string("togglePause")));
      }
      break;
    case kTrayCmdExit:
      DestroyWindow(hwnd);
      break;
    default:
      break;
  }
}
