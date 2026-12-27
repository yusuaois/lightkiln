#ifndef RUNNER_WINDOW_FRAME_H_
#define RUNNER_WINDOW_FRAME_H_

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <windows.h>

#include <memory>
#include <optional>
#include <vector>

// Lets Dart draw the title bar, see lib/state/window_frame_state.dart.
//
// The window keeps its style, so moving, resizing, snapping, the window menu
// and the animations still come from Windows. Only the title bar becomes part
// of the client area. Dart tells where to drag the window and where its
// buttons are.
class WindowFrame {
 public:
  // |view| is the child that covers the client area of |window|.
  WindowFrame(HWND window, HWND view, flutter::BinaryMessenger* messenger);
  ~WindowFrame();

  WindowFrame(const WindowFrame&) = delete;
  WindowFrame& operator=(const WindowFrame&) = delete;

  // Handles a message of the window. DefWindowProc handles it when there is no
  // result.
  std::optional<LRESULT> HandleMessage(UINT message,
                                       WPARAM wparam,
                                       LPARAM lparam);

 private:
  // Look of the maximize button, as WindowButtonState in Dart.
  enum class ButtonState { kIdle, kHovered, kPressed };

  void HandleCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);

  // Removes the title bar from the frame. |lparam| of WM_NCCALCSIZE.
  LRESULT CalculateClientArea(WPARAM wparam, LPARAM lparam);

  // The part of the window at |point| on the screen.
  LRESULT HitTest(POINT point);

  // Shows the window menu at |point| on the screen.
  void ShowMenu(POINT point);

  // Keeps |area|, the window while the user drags |edge|, large enough for the
  // page. |edge| and |area| of WM_SIZING.
  void LimitSize(WPARAM edge, RECT* area);

  void SetMaximizeButton(ButtonState state);
  void ToggleMaximize();

  const HWND window_;
  const HWND view_;
  flutter::MethodChannel<flutter::EncodableValue> channel_;

  // Whether Dart draws the title bar already.
  bool attached_ = false;

  // In the client area: the minimize, maximize and close buttons together, and
  // the areas that drag the window.
  RECT buttons_ = {};
  std::vector<RECT> drag_areas_;

  ButtonState maximize_button_ = ButtonState::kIdle;
  bool maximized_ = false;
};

#endif  // RUNNER_WINDOW_FRAME_H_
