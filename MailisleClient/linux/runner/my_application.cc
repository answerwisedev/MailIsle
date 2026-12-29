#include "my_application.h"

#include <flutter_linux/flutter_linux.h>
#include <limits.h>
#include <unistd.h>
#ifdef GDK_WINDOWING_X11
#include <gdk/gdkx.h>
#endif

#include <cstring>
#include <string>

#include "flutter/generated_plugin_registrant.h"

#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wdeprecated-declarations"

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
  GtkWindow* main_window;
  GtkStatusIcon* tray_icon;
  FlMethodChannel* notification_channel;
  gboolean quitting;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

static bool is_chinese_locale() {
  const char* lang = g_getenv("LC_ALL");
  if (!lang || !*lang) lang = g_getenv("LANG");
  return lang != nullptr && g_str_has_prefix(lang, "zh");
}

static void show_main_window(MyApplication* self) {
  if (self->main_window == nullptr) return;
  gtk_widget_show(GTK_WIDGET(self->main_window));
  gtk_window_deiconify(self->main_window);
  gtk_window_present(self->main_window);
}

static void on_tray_activate(GtkStatusIcon* /*icon*/, gpointer user_data) {
  show_main_window(MY_APPLICATION(user_data));
}

static void on_menu_open(GtkMenuItem* /*item*/, gpointer user_data) {
  show_main_window(MY_APPLICATION(user_data));
}

static void on_menu_quit(GtkMenuItem* /*item*/, gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  self->quitting = TRUE;
  g_application_quit(G_APPLICATION(self));
}

static void on_tray_popup_menu(GtkStatusIcon* icon, guint button,
                               guint activate_time, gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  GtkWidget* menu = gtk_menu_new();
  const bool zh = is_chinese_locale();

  GtkWidget* open_item = gtk_menu_item_new_with_label(
      zh ? "\xE6\x89\x93\xE5\xBC\x80\xE4\xBF\xA1\xE5\xB1\xBF MailIsle"
         : "Open MailIsle");
  g_signal_connect(open_item, "activate", G_CALLBACK(on_menu_open), self);
  gtk_menu_shell_append(GTK_MENU_SHELL(menu), open_item);

  gtk_menu_shell_append(GTK_MENU_SHELL(menu), gtk_separator_menu_item_new());

  GtkWidget* quit_item = gtk_menu_item_new_with_label(
      zh ? "\xE9\x80\x80\xE5\x87\xBA\xE4\xBF\xA1\xE5\xB1\xBF"
         : "Quit MailIsle");
  g_signal_connect(quit_item, "activate", G_CALLBACK(on_menu_quit), self);
  gtk_menu_shell_append(GTK_MENU_SHELL(menu), quit_item);

  gtk_widget_show_all(menu);
  gtk_menu_popup(GTK_MENU(menu), nullptr, nullptr,
                 gtk_status_icon_position_menu, icon, button, activate_time);
}

static gboolean on_window_delete_event(GtkWidget* widget, GdkEvent* /*event*/,
                                       gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  if (!self->quitting && self->tray_icon != nullptr &&
      gtk_status_icon_is_embedded(self->tray_icon)) {
    gtk_widget_hide(widget);
    return TRUE;
  }
  return FALSE;
}

static void update_tray_tooltip(MyApplication* self, int unread_count) {
  if (self->tray_icon == nullptr) return;
  const bool zh = is_chinese_locale();
  std::string tip;
  if (unread_count > 0) {
    if (zh) {
      tip = "\xE4\xBF\xA1\xE5\xB1\xBF MailIsle (" +
            std::to_string(unread_count) +
            " \xE5\xB0\x81\xE6\x9C\xAA\xE8\xAF\xBB)";
    } else {
      tip = "MailIsle (" + std::to_string(unread_count) + " unread)";
    }
  } else {
    tip = zh ? "\xE4\xBF\xA1\xE5\xB1\xBF MailIsle" : "MailIsle";
  }
  gtk_status_icon_set_tooltip_text(self->tray_icon, tip.c_str());
}

static void setup_tray_icon(MyApplication* self) {
  if (self->tray_icon != nullptr) return;
  char exe_path[PATH_MAX] = {};
  ssize_t len = readlink("/proc/self/exe", exe_path, sizeof(exe_path) - 1);
  GtkStatusIcon* icon = nullptr;
  if (len > 0) {
    exe_path[len] = '\0';
    g_autofree gchar* dir = g_path_get_dirname(exe_path);
    g_autofree gchar* asset = g_build_filename(
        dir, "data", "flutter_assets", "assets", "brand", "mark.png", nullptr);
    if (g_file_test(asset, G_FILE_TEST_EXISTS)) {
      icon = gtk_status_icon_new_from_file(asset);
    }
  }
  if (icon == nullptr) {
    icon = gtk_status_icon_new_from_icon_name("mail-unread");
  }
  self->tray_icon = icon;
  gtk_status_icon_set_title(icon, "MailIsle");
  update_tray_tooltip(self, 0);
  gtk_status_icon_set_visible(icon, TRUE);
  g_signal_connect(icon, "activate", G_CALLBACK(on_tray_activate), self);
  g_signal_connect(icon, "popup-menu", G_CALLBACK(on_tray_popup_menu), self);
}

static void desktop_notification_method_cb(FlMethodChannel* /*channel*/,
                                         FlMethodCall* method_call,
                                         gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  const gchar* method = fl_method_call_get_name(method_call);
  g_autoptr(FlMethodResponse) response = nullptr;
  if (g_strcmp0(method, "setBadge") == 0) {
    int count = 0;
    FlValue* args = fl_method_call_get_args(method_call);
    if (args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
      FlValue* val = fl_value_lookup_string(args, "count");
      if (val != nullptr && fl_value_get_type(val) == FL_VALUE_TYPE_INT) {
        count = static_cast<int>(fl_value_get_int(val));
      }
    }
    update_tray_tooltip(self, count > 0 ? count : 0);
    g_autoptr(FlValue) ok = fl_value_new_bool(TRUE);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(ok));
  } else {
    response = FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  }
  fl_method_call_respond(method_call, response, nullptr);
}

// Called when first Flutter frame received.
static void first_frame_cb(MyApplication* self, FlView* view) {
  gtk_widget_show(gtk_widget_get_toplevel(GTK_WIDGET(view)));
}

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);
  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));
  self->main_window = window;

  // Use a header bar when running in GNOME as this is the common style used
  // by applications and is the setup most users will be using (e.g. Ubuntu
  // desktop).
  // If running on X and not using GNOME then just use a traditional title bar
  // in case the window manager does more exotic layout, e.g. tiling.
  // If running on Wayland assume the header bar will work (may need changing
  // if future cases occur).
  gboolean use_header_bar = TRUE;
#ifdef GDK_WINDOWING_X11
  GdkScreen* screen = gtk_window_get_screen(window);
  if (GDK_IS_X11_SCREEN(screen)) {
    const gchar* wm_name = gdk_x11_screen_get_window_manager_name(screen);
    if (g_strcmp0(wm_name, "GNOME Shell") != 0) {
      use_header_bar = FALSE;
    }
  }
#endif
  if (use_header_bar) {
    GtkHeaderBar* header_bar = GTK_HEADER_BAR(gtk_header_bar_new());
    gtk_widget_show(GTK_WIDGET(header_bar));
    gtk_header_bar_set_title(header_bar, "MailIsle");
    gtk_header_bar_set_show_close_button(header_bar, TRUE);
    gtk_window_set_titlebar(window, GTK_WIDGET(header_bar));
  } else {
    gtk_window_set_title(window, "MailIsle");
  }

  gtk_window_set_default_size(window, 1280, 720);

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  fl_dart_project_set_dart_entrypoint_arguments(
      project, self->dart_entrypoint_arguments);

  FlView* view = fl_view_new(project);
  GdkRGBA background_color;
  // Background defaults to black, override it here if necessary, e.g. #00000000
  // for transparent.
  gdk_rgba_parse(&background_color, "#000000");
  fl_view_set_background_color(view, &background_color);
  gtk_widget_show(GTK_WIDGET(view));
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));

  // Show the window when Flutter renders.
  // Requires the view to be realized so we can start rendering.
  g_signal_connect_swapped(view, "first-frame", G_CALLBACK(first_frame_cb),
                           self);
  g_signal_connect(window, "delete-event", G_CALLBACK(on_window_delete_event),
                   self);
  gtk_widget_realize(GTK_WIDGET(view));

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));

  FlEngine* engine = fl_view_get_engine(view);
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  self->notification_channel = fl_method_channel_new(
      fl_engine_get_binary_messenger(engine),
      "ac.answer.mailisle/desktop_notifications", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(
      self->notification_channel, desktop_notification_method_cb, self,
      nullptr);

  setup_tray_icon(self);

  gtk_widget_grab_focus(GTK_WIDGET(view));
}

// Implements GApplication::local_command_line.
static gboolean my_application_local_command_line(GApplication* application,
                                                  gchar*** arguments,
                                                  int* exit_status) {
  MyApplication* self = MY_APPLICATION(application);
  // Strip out the first argument as it is the binary name.
  self->dart_entrypoint_arguments = g_strdupv(*arguments + 1);

  g_autoptr(GError) error = nullptr;
  if (!g_application_register(application, nullptr, &error)) {
    g_warning("Failed to register: %s", error->message);
    *exit_status = 1;
    return TRUE;
  }

  g_application_activate(application);
  *exit_status = 0;

  return TRUE;
}

// Implements GApplication::startup.
static void my_application_startup(GApplication* application) {
  // MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application startup.

  G_APPLICATION_CLASS(my_application_parent_class)->startup(application);
}

// Implements GApplication::shutdown.
static void my_application_shutdown(GApplication* application) {
  // MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application shutdown.

  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

// Implements GObject::dispose.
static void my_application_dispose(GObject* object) {
  MyApplication* self = MY_APPLICATION(object);
  g_clear_object(&self->notification_channel);
  g_clear_object(&self->tray_icon);
  g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
  G_OBJECT_CLASS(my_application_parent_class)->dispose(object);
}

static void my_application_class_init(MyApplicationClass* klass) {
  G_APPLICATION_CLASS(klass)->activate = my_application_activate;
  G_APPLICATION_CLASS(klass)->local_command_line =
      my_application_local_command_line;
  G_APPLICATION_CLASS(klass)->startup = my_application_startup;
  G_APPLICATION_CLASS(klass)->shutdown = my_application_shutdown;
  G_OBJECT_CLASS(klass)->dispose = my_application_dispose;
}

static void my_application_init(MyApplication* self) {}

MyApplication* my_application_new() {
  // Set the program name to the application ID, which helps various systems
  // like GTK and desktop environments map this running application to its
  // corresponding .desktop file. This ensures better integration by allowing
  // the application to be recognized beyond its binary name.
  g_set_prgname(APPLICATION_ID);

  return MY_APPLICATION(g_object_new(my_application_get_type(),
                                     "application-id", APPLICATION_ID, "flags",
                                     G_APPLICATION_NON_UNIQUE, nullptr));
}

#pragma GCC diagnostic pop
