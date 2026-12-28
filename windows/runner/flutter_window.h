#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/encodable_value.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>

#include <memory>

#include "win32_window.h"
#include "window_frame.h"

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  // Asks the app whether it may exit, and closes the window when it agrees.
  void RequestExit();

  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;

  // Tells Dart that a device was plugged in or removed.
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> devices_;

  // Changes the icon of the app.
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> icon_;

  // Lets Dart draw the title bar.
  std::unique_ptr<WindowFrame> frame_;

  // Whether the app agreed to exit.
  bool may_exit_ = false;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
