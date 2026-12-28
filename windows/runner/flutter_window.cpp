#include "flutter_window.h"

#include <flutter/standard_method_codec.h>

#include <optional>
#include <string_view>

#include "flutter/generated_plugin_registrant.h"
#include "icon_style.h"
#include "resource.h"
#include "utils.h"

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
  devices_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      flutter_controller_->engine()->messenger(), "lightkiln/devices",
      &flutter::StandardMethodCodec::GetInstance());
  icon_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      flutter_controller_->engine()->messenger(), "lightkiln/icon",
      &flutter::StandardMethodCodec::GetInstance());
  icon_->SetMethodCallHandler([this](const auto& call, auto result) {
    const auto* style = std::get_if<int32_t>(call.arguments());
    std::vector<std::wstring> left;
    if (call.method_name() != "set" || !style) {
      result->NotImplemented();
    } else if (!SetIconStyle(GetHandle(), IDI_APP_ICON + *style, &left)) {
      result->Error("icon", "No such icon");
    } else {
      flutter::EncodableList paths;
      for (const auto& path : left) {
        paths.emplace_back(Utf8FromUtf16(path.c_str()));
      }
      result->Success(flutter::EncodableValue(paths));
    }
  });
  SetChildContent(flutter_controller_->view()->GetNativeWindow());
  frame_ = std::make_unique<WindowFrame>(
      GetHandle(), flutter_controller_->view()->GetNativeWindow(),
      flutter_controller_->engine()->messenger());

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
  devices_ = nullptr;
  icon_ = nullptr;
  frame_ = nullptr;
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

void FlutterWindow::RequestExit() {
  // The message that the engine sends, see didRequestAppExit in Dart.
  constexpr std::string_view request =
      R"({"method":"System.requestAppExit","args":[{"type":"cancelable"}]})";
  flutter_controller_->engine()->messenger()->Send(
      "flutter/platform", reinterpret_cast<const uint8_t*>(request.data()),
      request.size(), [this](const uint8_t* reply, size_t size) {
        const std::string_view answer(reinterpret_cast<const char*>(reply),
                                      size);
        // Empty when Dart does not listen.
        if (answer.empty() || answer == R"([{"response":"exit"}])") {
          may_exit_ = true;
          // The engine must not be destroyed while it runs this callback.
          ::PostMessage(GetHandle(), WM_CLOSE, 0, 0);
        }
      });
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  // Pressing and releasing Alt alone would open the system menu and swallow the next key. For Alt +
  // Space lparam is that character, which still opens the menu.
  if (message == WM_SYSCOMMAND && (wparam & 0xFFF0) == SC_KEYMENU &&
      lparam == 0) {
    return 0;
  }

  // The engine asks the app only when the process has no other window, and it also counts the hidden
  // ones that Windows keeps after a file dialog. So the window asks here, and the engine never sees
  // the message.
  if (message == WM_CLOSE && flutter_controller_) {
    if (may_exit_) {
      return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
    }
    RequestExit();
    return 0;
  }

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
    // A device was connected or removed. Comes for any device, also when a camera changes its USB
    // mode. The Dart side waits until it settles (CameraArrivals).
    case WM_DEVICECHANGE:
      if (devices_) {
        devices_->InvokeMethod("changed", nullptr);
      }
      break;
  }

  if (frame_) {
    std::optional<LRESULT> result =
        frame_->HandleMessage(message, wparam, lparam);
    if (result) {
      return *result;
    }
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
