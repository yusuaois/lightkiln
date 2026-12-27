#include "window_frame.h"

#include <cstring>
#include <vector>

struct WindowFrame {
  GtkWindow* window;
  GtkWidget* header_bar;
  GtkWidget* view;
  FlMethodChannel* channel;
  GtkGesture* press;
  GtkGesture* drag;

  // Areas of the view that drag the window, in physical pixels.
  std::vector<GdkRectangle> drag_areas;
};

static void window_frame_free(gpointer data) {
  auto* self = static_cast<WindowFrame*>(data);
  g_object_unref(self->drag);
  g_object_unref(self->press);
  g_object_unref(self->channel);
  delete self;
}

static void toggle_maximize(GtkWindow* window) {
  if (gtk_window_is_maximized(window)) {
    gtk_window_unmaximize(window);
  } else {
    gtk_window_maximize(window);
  }
}

// Whether the window is dragged at |x|, |y| in the window.
static gboolean is_drag_area(WindowFrame* self, gdouble x, gdouble y) {
  gint view_x, view_y;
  gtk_widget_translate_coordinates(GTK_WIDGET(self->window), self->view,
                                   static_cast<gint>(x), static_cast<gint>(y),
                                   &view_x, &view_y);
  const gint scale = gtk_widget_get_scale_factor(self->view);
  const GdkRectangle point = {view_x * scale, view_y * scale, 1, 1};
  for (const GdkRectangle& area : self->drag_areas) {
    if (gdk_rectangle_intersect(&area, &point, nullptr)) {
      return TRUE;
    }
  }
  return FALSE;
}

// Handles GtkGestureMultiPress::pressed. In a drag area the view does not get
// the press.
static void pressed_cb(GtkGestureMultiPress* press,
                       gint n_press,
                       gdouble x,
                       gdouble y,
                       gpointer user_data) {
  auto* self = static_cast<WindowFrame*>(user_data);
  GtkGesture* gesture = GTK_GESTURE(press);
  if (!is_drag_area(self, x, y)) {
    gtk_gesture_set_state(gesture, GTK_EVENT_SEQUENCE_DENIED);
    return;
  }
  gtk_gesture_set_state(gesture, GTK_EVENT_SEQUENCE_CLAIMED);

  const guint button =
      gtk_gesture_single_get_current_button(GTK_GESTURE_SINGLE(press));
  if (button == GDK_BUTTON_PRIMARY && n_press == 2) {
    toggle_maximize(self->window);
  } else if (button == GDK_BUTTON_SECONDARY) {
    GdkEventSequence* sequence =
        gtk_gesture_single_get_current_sequence(GTK_GESTURE_SINGLE(press));
    const GdkEvent* event = gtk_gesture_get_last_event(gesture, sequence);
    gdk_window_show_window_menu(gtk_widget_get_window(GTK_WIDGET(self->window)),
                                const_cast<GdkEvent*>(event));
  }
}

// Handles GtkGestureDrag::drag-update. Moves the window only after some
// distance, so that a double click still arrives.
static void dragged_cb(GtkGestureDrag* drag,
                       gdouble offset_x,
                       gdouble offset_y,
                       gpointer user_data) {
  auto* self = static_cast<WindowFrame*>(user_data);
  if (!gtk_drag_check_threshold(GTK_WIDGET(self->window), 0, 0,
                                static_cast<gint>(offset_x),
                                static_cast<gint>(offset_y))) {
    return;
  }
  GdkWindow* window = gtk_widget_get_window(GTK_WIDGET(self->window));
  gdouble x, y;
  gtk_gesture_drag_get_start_point(drag, &x, &y);
  gint root_x, root_y;
  gdk_window_get_root_coords(window, static_cast<gint>(x),
                             static_cast<gint>(y), &root_x, &root_y);
  gdk_window_begin_move_drag_for_device(
      window, gtk_gesture_get_device(GTK_GESTURE(drag)), GDK_BUTTON_PRIMARY,
      root_x, root_y, gtk_get_current_event_time());

  // The window manager has the pointer now, so no release arrives.
  gtk_event_controller_reset(GTK_EVENT_CONTROLLER(self->press));
  gtk_event_controller_reset(GTK_EVENT_CONTROLLER(self->drag));
}

// Handles GtkWidget::window-state-event.
static gboolean window_state_cb(GtkWidget* widget,
                                GdkEventWindowState* event,
                                gpointer user_data) {
  auto* self = static_cast<WindowFrame*>(user_data);
  if (event->changed_mask & GDK_WINDOW_STATE_MAXIMIZED) {
    g_autoptr(FlValue) maximized = fl_value_new_bool(
        (event->new_window_state & GDK_WINDOW_STATE_MAXIMIZED) != 0);
    fl_method_channel_invoke_method(self->channel, "maximized", maximized,
                                    nullptr, nullptr, nullptr);
  }
  return FALSE;
}

static void set_areas(WindowFrame* self, FlValue* edges) {
  const int32_t* edge = fl_value_get_int32_list(edges);
  self->drag_areas.clear();
  // First the buttons, which only Windows needs.
  for (size_t i = 4; i + 4 <= fl_value_get_length(edges); i += 4) {
    self->drag_areas.push_back({edge[i], edge[i + 1], edge[i + 2] - edge[i],
                                edge[i + 3] - edge[i + 1]});
  }
}

static void method_call_cb(FlMethodChannel* channel,
                           FlMethodCall* call,
                           gpointer user_data) {
  auto* self = static_cast<WindowFrame*>(user_data);
  const gchar* method = fl_method_call_get_name(call);
  g_autoptr(FlValue) result = nullptr;
  if (strcmp(method, "isMaximized") == 0) {
    result = fl_value_new_bool(gtk_window_is_maximized(self->window));
  } else if (strcmp(method, "attach") == 0) {
    gtk_widget_hide(self->header_bar);
  } else if (strcmp(method, "setAreas") == 0) {
    set_areas(self, fl_method_call_get_args(call));
  } else if (strcmp(method, "minimize") == 0) {
    gtk_window_iconify(self->window);
  } else if (strcmp(method, "toggleMaximize") == 0) {
    toggle_maximize(self->window);
  } else if (strcmp(method, "close") == 0) {
    gtk_window_close(self->window);
  } else {
    fl_method_call_respond_not_implemented(call, nullptr);
    return;
  }
  fl_method_call_respond_success(call, result, nullptr);
}

void window_frame_new(GtkWindow* window, GtkWidget* header_bar, FlView* view) {
  auto* self = new WindowFrame();
  self->window = window;
  self->header_bar = header_bar;
  self->view = GTK_WIDGET(view);
  g_object_set_data_full(G_OBJECT(window), "window-frame", self,
                         window_frame_free);

  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  self->channel = fl_method_channel_new(
      fl_engine_get_binary_messenger(fl_view_get_engine(view)),
      "lightkiln/window", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(self->channel, method_call_cb, self,
                                            nullptr);

  self->press = gtk_gesture_multi_press_new(GTK_WIDGET(window));
  gtk_gesture_single_set_button(GTK_GESTURE_SINGLE(self->press), 0);
  g_signal_connect(self->press, "pressed", G_CALLBACK(pressed_cb), self);
  self->drag = gtk_gesture_drag_new(GTK_WIDGET(window));
  g_signal_connect(self->drag, "drag-update", G_CALLBACK(dragged_cb), self);
  gtk_gesture_group(self->press, self->drag);
  // Before the view, which would take the press.
  for (GtkGesture* gesture : {self->press, self->drag}) {
    gtk_event_controller_set_propagation_phase(GTK_EVENT_CONTROLLER(gesture),
                                               GTK_PHASE_CAPTURE);
  }

  g_signal_connect(window, "window-state-event", G_CALLBACK(window_state_cb),
                   self);
}
