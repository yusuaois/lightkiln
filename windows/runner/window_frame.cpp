#include "window_frame.h"

#include <flutter/standard_method_codec.h>
#include <shellapi.h>
#include <windowsx.h>

#include <algorithm>

namespace {

using flutter::EncodableValue;

// The smallest client area the user can drag the window to, in logical pixels.
constexpr int kMinimumWidth = 400;
constexpr int kMinimumHeight = 550;

// The procedure of the view before ViewProc.
WNDPROC g_view_proc = nullptr;

// The view covers the client area. Where the window acts as the title bar, the
// mouse belongs to the window.
LRESULT CALLBACK ViewProc(HWND view,
                          UINT message,
                          WPARAM wparam,
                          LPARAM lparam) {
  if (message == WM_NCHITTEST &&
      ::SendMessageW(::GetParent(view), message, wparam, lparam) != HTCLIENT) {
    return HTTRANSPARENT;
  }
  return ::CallWindowProcW(g_view_proc, view, message, wparam, lparam);
}

// Thickness of the edge for resizing |window|. A maximized window is larger
// than the screen by this much on each side.
int EdgeThickness(HWND window) {
  const UINT dpi = ::GetDpiForWindow(window);
  return ::GetSystemMetricsForDpi(SM_CYSIZEFRAME, dpi) +
         ::GetSystemMetricsForDpi(SM_CXPADDEDBORDER, dpi);
}

// Makes room in |area|, which fills a screen, at the edges where a taskbar is
// hidden. It doesn't appear over a window that covers the edge.
void LeaveHiddenTaskbars(RECT* area) {
  APPBARDATA bar = {};
  bar.cbSize = sizeof(bar);
  if (!(::SHAppBarMessage(ABM_GETSTATE, &bar) & ABS_AUTOHIDE)) {
    return;
  }
  MONITORINFO monitor = {};
  monitor.cbSize = sizeof(monitor);
  ::GetMonitorInfoW(::MonitorFromRect(area, MONITOR_DEFAULTTONEAREST),
                    &monitor);
  const auto room = [&](UINT edge) {
    bar.uEdge = edge;
    bar.rc = monitor.rcMonitor;
    return ::SHAppBarMessage(ABM_GETAUTOHIDEBAREX, &bar) ? 2 : 0;
  };
  area->left += room(ABE_LEFT);
  area->top += room(ABE_TOP);
  area->right -= room(ABE_RIGHT);
  area->bottom -= room(ABE_BOTTOM);
}

}  // namespace

WindowFrame::WindowFrame(HWND window,
                         HWND view,
                         flutter::BinaryMessenger* messenger)
    : window_(window),
      view_(view),
      channel_(messenger,
               "lightkiln/window",
               &flutter::StandardMethodCodec::GetInstance()) {
  channel_.SetMethodCallHandler([this](const auto& call, auto result) {
    HandleCall(call, std::move(result));
  });
  g_view_proc = reinterpret_cast<WNDPROC>(::SetWindowLongPtrW(
      view, GWLP_WNDPROC, reinterpret_cast<LONG_PTR>(ViewProc)));
}

WindowFrame::~WindowFrame() {
  channel_.SetMethodCallHandler(nullptr);
  ::SetWindowLongPtrW(view_, GWLP_WNDPROC,
                      reinterpret_cast<LONG_PTR>(g_view_proc));
}

void WindowFrame::HandleCall(
    const flutter::MethodCall<EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<EncodableValue>> result) {
  const std::string& method = call.method_name();
  if (method == "isMaximized") {
    result->Success(EncodableValue(maximized_));
    return;
  }
  if (method == "attach") {
    attached_ = true;
    ::SetWindowPos(window_, nullptr, 0, 0, 0, 0,
                   SWP_FRAMECHANGED | SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER |
                       SWP_NOOWNERZORDER | SWP_NOACTIVATE);
  } else if (method == "setAreas") {
    const auto& edges = std::get<std::vector<int32_t>>(*call.arguments());
    drag_areas_.clear();
    for (size_t i = 0; i + 4 <= edges.size(); i += 4) {
      const RECT area = {edges[i], edges[i + 1], edges[i + 2], edges[i + 3]};
      if (i == 0) {
        buttons_ = area;
      } else {
        drag_areas_.push_back(area);
      }
    }
  } else if (method == "minimize") {
    ::PostMessageW(window_, WM_SYSCOMMAND, SC_MINIMIZE, 0);
  } else if (method == "toggleMaximize") {
    ToggleMaximize();
  } else if (method == "close") {
    ::PostMessageW(window_, WM_SYSCOMMAND, SC_CLOSE, 0);
  } else {
    result->NotImplemented();
    return;
  }
  result->Success();
}

std::optional<LRESULT> WindowFrame::HandleMessage(UINT message,
                                                  WPARAM wparam,
                                                  LPARAM lparam) {
  if (message == WM_SIZE && wparam != SIZE_MINIMIZED &&
      maximized_ != (wparam == SIZE_MAXIMIZED)) {
    maximized_ = !maximized_;
    channel_.InvokeMethod("maximized",
                          std::make_unique<EncodableValue>(maximized_));
  }
  if (message == WM_SIZING) {
    LimitSize(wparam, reinterpret_cast<RECT*>(lparam));
    return TRUE;
  }
  if (!attached_) {
    return std::nullopt;
  }

  const bool on_title_bar = wparam == HTCAPTION;
  const bool on_maximize_button = wparam == HTMAXBUTTON;
  const POINT point = {GET_X_LPARAM(lparam), GET_Y_LPARAM(lparam)};
  switch (message) {
    case WM_NCCALCSIZE:
      return CalculateClientArea(wparam, lparam);

    case WM_NCHITTEST:
      return HitTest(point);

    // Windows itself must see the mouse on the maximize button too: Windows 11
    // shows the snap layouts there.
    case WM_NCMOUSEMOVE:
      if (!on_maximize_button) {
        SetMaximizeButton(ButtonState::kIdle);
      } else if (maximize_button_ == ButtonState::kIdle) {
        TRACKMOUSEEVENT leave = {};
        leave.cbSize = sizeof(leave);
        leave.dwFlags = TME_LEAVE | TME_NONCLIENT;
        leave.hwndTrack = window_;
        ::TrackMouseEvent(&leave);
        SetMaximizeButton(ButtonState::kHovered);
      }
      break;
    case WM_NCMOUSELEAVE:
      SetMaximizeButton(ButtonState::kIdle);
      break;

    // On a press DefWindowProc would paint a button of its own.
    case WM_NCLBUTTONDOWN:
    case WM_NCLBUTTONDBLCLK:
      if (on_maximize_button) {
        SetMaximizeButton(ButtonState::kPressed);
        return 0;
      }
      break;
    case WM_NCLBUTTONUP:
      if (on_maximize_button) {
        if (maximize_button_ == ButtonState::kPressed) {
          ToggleMaximize();
        }
        SetMaximizeButton(ButtonState::kIdle);
        return 0;
      }
      break;

    // DefWindowProc shows the menu only where a title bar of its own would be.
    case WM_NCRBUTTONDOWN:
      if (on_title_bar) {
        return 0;
      }
      break;
    case WM_NCRBUTTONUP:
      if (on_title_bar) {
        ShowMenu(point);
        return 0;
      }
      break;
  }
  return std::nullopt;
}

LRESULT WindowFrame::CalculateClientArea(WPARAM wparam, LPARAM lparam) {
  // Both structures that |lparam| can point to start with this rectangle. It
  // goes in as the window and comes out as the client area.
  RECT* area = reinterpret_cast<RECT*>(lparam);
  const LONG top = area->top;
  const LRESULT result =
      ::DefWindowProcW(window_, WM_NCCALCSIZE, wparam, lparam);
  area->top = top;
  // A maximized window can be minimized, then it has no client area.
  if (::IsZoomed(window_) && !::IsIconic(window_)) {
    area->top += EdgeThickness(window_);
    LeaveHiddenTaskbars(area);
  }
  return result;
}

LRESULT WindowFrame::HitTest(POINT point) {
  // The edges on the left, on the right and at the bottom are still outside of
  // the client area.
  const LRESULT result = ::DefWindowProcW(window_, WM_NCHITTEST, 0,
                                          MAKELPARAM(point.x, point.y));
  if (result != HTCLIENT) {
    return result;
  }
  ::ScreenToClient(window_, &point);

  // The edge at the top is inside. Above the buttons it is only a line, as in
  // other windows, because the mouse gets there easily.
  const bool on_buttons = ::PtInRect(&buttons_, point);
  const int edge = EdgeThickness(window_);
  if (!::IsZoomed(window_) && point.y < (on_buttons ? 1 : edge)) {
    RECT area;
    ::GetClientRect(window_, &area);
    const int corner = 2 * edge;
    return point.x < corner                 ? HTTOPLEFT
           : point.x >= area.right - corner ? HTTOPRIGHT
                                            : HTTOP;
  }
  if (on_buttons) {
    const LONG width = (buttons_.right - buttons_.left) / 3;
    const LONG x = point.x - buttons_.left;
    return x >= width && x < 2 * width ? HTMAXBUTTON : HTCLIENT;
  }
  for (const RECT& area : drag_areas_) {
    if (::PtInRect(&area, point)) {
      return HTCAPTION;
    }
  }
  return HTCLIENT;
}

void WindowFrame::ShowMenu(POINT point) {
  const HMENU menu = ::GetSystemMenu(window_, FALSE);
  const auto enable = [menu](UINT item, bool enabled) {
    ::EnableMenuItem(menu, item, enabled ? MF_ENABLED : MF_GRAYED);
  };
  enable(SC_RESTORE, maximized_);
  enable(SC_MOVE, !maximized_);
  enable(SC_SIZE, !maximized_);
  enable(SC_MAXIMIZE, !maximized_);
  const UINT align =
      ::GetSystemMetrics(SM_MENUDROPALIGNMENT) ? TPM_RIGHTALIGN : TPM_LEFTALIGN;
  const int command = ::TrackPopupMenu(menu, TPM_RETURNCMD | align, point.x,
                                       point.y, 0, window_, nullptr);
  if (command) {
    ::PostMessageW(window_, WM_SYSCOMMAND, command, 0);
  }
}

void WindowFrame::LimitSize(WPARAM edge, RECT* area) {
  // WM_GETMINMAXINFO would also limit snapping, and a quarter of a screen can be
  // smaller. A window that is smaller already just doesn't shrink further.
  RECT window, client;
  ::GetWindowRect(window_, &window);
  ::GetClientRect(window_, &client);
  const int dpi = static_cast<int>(::GetDpiForWindow(window_));
  const auto least = [dpi](LONG window_size, LONG client_size, int minimum) {
    const LONG spare = client_size - ::MulDiv(minimum, dpi, 96);
    return window_size - std::max<LONG>(spare, 0);
  };
  const LONG width =
      least(window.right - window.left, client.right, kMinimumWidth);
  const LONG height =
      least(window.bottom - window.top, client.bottom, kMinimumHeight);

  if (edge == WMSZ_LEFT || edge == WMSZ_TOPLEFT || edge == WMSZ_BOTTOMLEFT) {
    area->left = std::min(area->left, area->right - width);
  } else {
    area->right = std::max(area->right, area->left + width);
  }
  if (edge == WMSZ_TOP || edge == WMSZ_TOPLEFT || edge == WMSZ_TOPRIGHT) {
    area->top = std::min(area->top, area->bottom - height);
  } else {
    area->bottom = std::max(area->bottom, area->top + height);
  }
}

void WindowFrame::SetMaximizeButton(ButtonState state) {
  if (state == maximize_button_) {
    return;
  }
  maximize_button_ = state;
  channel_.InvokeMethod(
      "maximizeButton",
      std::make_unique<EncodableValue>(static_cast<int32_t>(state)));
}

void WindowFrame::ToggleMaximize() {
  ::PostMessageW(window_, WM_SYSCOMMAND,
                 ::IsZoomed(window_) ? SC_RESTORE : SC_MAXIMIZE, 0);
}
