#ifndef RUNNER_WINDOW_FRAME_H_
#define RUNNER_WINDOW_FRAME_H_

#include <flutter_linux/flutter_linux.h>
#include <gtk/gtk.h>

// Lets Dart draw the title bar of |window| in place of |header_bar|, see
// lib/state/window_frame_state.dart.
//
// GTK still draws the shadow and resizes the window at its edges. Dart tells
// where to drag the window. Lasts as long as |window|.
void window_frame_new(GtkWindow* window, GtkWidget* header_bar, FlView* view);

#endif  // RUNNER_WINDOW_FRAME_H_
