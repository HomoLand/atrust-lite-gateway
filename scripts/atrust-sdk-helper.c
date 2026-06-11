#define _GNU_SOURCE

#include <arpa/inet.h>
#include <ctype.h>
#include <dirent.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/select.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include <utime.h>

#define DEFAULT_SDK_PATH "/usr/share/sangfor/aTrust/resources/bin/libaTrustSDK.so"
#define DEFAULT_SERVER ""
#define DEFAULT_HELPER_ENV_FILE "/root/.atrust-lite/helper.env"
#define DEFAULT_CONNECTED_SIGNAL_FILE "/root/.atrust-lite/connected.request"
#define DEFAULT_SDK_API_LOG "/home/sangfor/.aTrust/logs/SdkApi.log"
#define DEFAULT_VPN_ROOT "/usr/share/sangfor/aTrust"
#define DEFAULT_VPN_BIN "/usr/share/sangfor/aTrust/resources/bin"
#define DEFAULT_MICROSOCKS_BIN "/opt/atrust-lite/microsocks"
#define DEFAULT_SOCKS_BIND "0.0.0.0"
#define DEFAULT_SOCKS_PID_FILE "/run/atrust-socks.pid"
#define DEFAULT_SOCKS_GATE_STATE_FILE "/root/.atrust-lite/socks-gate.state"

#define AUTH_OK 0
#define AUTH_SMS 2

typedef int (*atrust_initial_fn)(const char *);
typedef void (*atrust_uninitial_fn)(void);
typedef void (*atrust_free_fn)(void *);
typedef int (*atrust_query_status_fn)(void **);
typedef int (*atrust_login_pwd_fn)(const char *, const char *, unsigned char, int *, void **);
typedef int (*atrust_fetch_sms_fn)(void **);
typedef int (*atrust_login_sms_fn)(const char *, int *, void **);
typedef int (*atrust_logout_fn)(void);

typedef struct {
  char sdk_path[512];
  char server[512];
  char helper_env_file[512];
  char bind_addr[128];
  int port;
  char token[512];
  char username[512];
  char password[512];
  char domain[128];
  char connected_signal_file[512];
  char vpn_root[512];
  char vpn_bin[512];
  char socks_bin[512];
  char socks_bind[128];
  char socks_pid_file[512];
  char socks_gate_state_file[512];
  int socks_port;
  char sdk_api_log[512];
  int pending_sms_ttl_seconds;
} Config;

typedef struct {
  int sdk_code;
  int connected;
  int pending_sms;
  int user_status;
  int tunnel_status;
} Status;

typedef struct {
  void *handle;
  int initialized;
  int pending_sms;
  time_t pending_sms_since;
  int last_next_auth;
  atrust_initial_fn initial;
  atrust_uninitial_fn uninitial;
  atrust_free_fn free_ptr;
  atrust_query_status_fn query_status;
  atrust_login_pwd_fn login_pwd;
  atrust_fetch_sms_fn fetch_sms;
  atrust_login_sms_fn login_sms;
  atrust_logout_fn logout;
} Sdk;

static Config g_config;
static Sdk g_sdk;

static int contains_process(const char *needle);
static int atrust_runtime_active(void);
static const char *ensure_socks_proxy(void);
static const char *reset_socks_proxy(void);
static void write_socks_gate_state(const char *state);
static const char *stop_core(void);
static const char *stop_xtunnel(void);
static int env_flag_enabled(const char *name, int fallback);

static const char *env_value(const char *name, const char *fallback) {
  const char *value = getenv(name);
  if (value && value[0]) {
    return value;
  }
  return fallback;
}

static void copy_string(char *dest, size_t size, const char *src) {
  if (!src) {
    src = "";
  }
  snprintf(dest, size, "%s", src);
}

static char *trim(char *value) {
  while (*value && isspace((unsigned char)*value)) {
    value++;
  }
  char *end = value + strlen(value);
  while (end > value && isspace((unsigned char)end[-1])) {
    *--end = '\0';
  }
  if ((value[0] == '"' || value[0] == '\'') && value[strlen(value) - 1] == value[0]) {
    value[strlen(value) - 1] = '\0';
    value++;
  }
  return value;
}

static void set_config_value(const char *key, const char *value) {
  if (strcmp(key, "ATRUST_SDK_LIB") == 0) copy_string(g_config.sdk_path, sizeof(g_config.sdk_path), value);
  else if (strcmp(key, "ATRUST_SERVER") == 0) copy_string(g_config.server, sizeof(g_config.server), value);
  else if (strcmp(key, "ATRUST_HELPER_BIND") == 0) copy_string(g_config.bind_addr, sizeof(g_config.bind_addr), value);
  else if (strcmp(key, "ATRUST_HELPER_PORT") == 0) g_config.port = atoi(value);
  else if (strcmp(key, "ATRUST_HELPER_TOKEN") == 0) copy_string(g_config.token, sizeof(g_config.token), value);
  else if (strcmp(key, "ATRUST_USERNAME") == 0) copy_string(g_config.username, sizeof(g_config.username), value);
  else if (strcmp(key, "ATRUST_PASSWORD") == 0) copy_string(g_config.password, sizeof(g_config.password), value);
  else if (strcmp(key, "ATRUST_DOMAIN") == 0) copy_string(g_config.domain, sizeof(g_config.domain), value);
  else if (strcmp(key, "ATRUST_CONNECTED_SIGNAL_FILE") == 0) copy_string(g_config.connected_signal_file, sizeof(g_config.connected_signal_file), value);
  else if (strcmp(key, "VPN_ROOT") == 0) copy_string(g_config.vpn_root, sizeof(g_config.vpn_root), value);
  else if (strcmp(key, "VPN_BIN") == 0) copy_string(g_config.vpn_bin, sizeof(g_config.vpn_bin), value);
  else if (strcmp(key, "ATRUST_MICROSOCKS_BIN") == 0) copy_string(g_config.socks_bin, sizeof(g_config.socks_bin), value);
  else if (strcmp(key, "ATRUST_SOCKS_BIND") == 0) copy_string(g_config.socks_bind, sizeof(g_config.socks_bind), value);
  else if (strcmp(key, "ATRUST_SOCKS_PORT") == 0) g_config.socks_port = atoi(value);
  else if (strcmp(key, "ATRUST_SOCKS_PID_FILE") == 0) copy_string(g_config.socks_pid_file, sizeof(g_config.socks_pid_file), value);
  else if (strcmp(key, "ATRUST_SOCKS_GATE_STATE_FILE") == 0) copy_string(g_config.socks_gate_state_file, sizeof(g_config.socks_gate_state_file), value);
  else if (strcmp(key, "ATRUST_SDK_API_LOG") == 0) copy_string(g_config.sdk_api_log, sizeof(g_config.sdk_api_log), value);
  else if (strcmp(key, "ATRUST_PENDING_SMS_TTL_SECONDS") == 0) g_config.pending_sms_ttl_seconds = atoi(value);
}

static void load_env_file(const char *path) {
  FILE *file = fopen(path, "r");
  if (!file) {
    return;
  }
  char line[2048];
  while (fgets(line, sizeof(line), file)) {
    char *text = trim(line);
    if (!text[0] || text[0] == '#') {
      continue;
    }
    char *eq = strchr(text, '=');
    if (!eq) {
      continue;
    }
    *eq = '\0';
    char *key = trim(text);
    char *value = trim(eq + 1);
    set_config_value(key, value);
  }
  fclose(file);
}

static void load_config(void) {
  copy_string(g_config.sdk_path, sizeof(g_config.sdk_path), env_value("ATRUST_SDK_LIB", DEFAULT_SDK_PATH));
  copy_string(g_config.server, sizeof(g_config.server), env_value("ATRUST_SERVER", DEFAULT_SERVER));
  copy_string(g_config.helper_env_file, sizeof(g_config.helper_env_file), env_value("ATRUST_HELPER_ENV_FILE", DEFAULT_HELPER_ENV_FILE));
  copy_string(g_config.bind_addr, sizeof(g_config.bind_addr), env_value("ATRUST_HELPER_BIND", "0.0.0.0"));
  g_config.port = atoi(env_value("ATRUST_HELPER_PORT", "54680"));
  copy_string(g_config.domain, sizeof(g_config.domain), env_value("ATRUST_DOMAIN", ""));
  copy_string(g_config.connected_signal_file, sizeof(g_config.connected_signal_file),
              env_value("ATRUST_CONNECTED_SIGNAL_FILE", DEFAULT_CONNECTED_SIGNAL_FILE));
  copy_string(g_config.vpn_root, sizeof(g_config.vpn_root), env_value("VPN_ROOT", DEFAULT_VPN_ROOT));
  copy_string(g_config.vpn_bin, sizeof(g_config.vpn_bin), env_value("VPN_BIN", DEFAULT_VPN_BIN));
  copy_string(g_config.socks_bin, sizeof(g_config.socks_bin), env_value("ATRUST_MICROSOCKS_BIN", DEFAULT_MICROSOCKS_BIN));
  copy_string(g_config.socks_bind, sizeof(g_config.socks_bind), env_value("ATRUST_SOCKS_BIND", DEFAULT_SOCKS_BIND));
  g_config.socks_port = atoi(env_value("ATRUST_SOCKS_PORT", "1080"));
  copy_string(g_config.socks_pid_file, sizeof(g_config.socks_pid_file), env_value("ATRUST_SOCKS_PID_FILE", DEFAULT_SOCKS_PID_FILE));
  copy_string(g_config.socks_gate_state_file, sizeof(g_config.socks_gate_state_file), env_value("ATRUST_SOCKS_GATE_STATE_FILE", DEFAULT_SOCKS_GATE_STATE_FILE));
  copy_string(g_config.sdk_api_log, sizeof(g_config.sdk_api_log), env_value("ATRUST_SDK_API_LOG", DEFAULT_SDK_API_LOG));
  g_config.pending_sms_ttl_seconds = atoi(env_value("ATRUST_PENDING_SMS_TTL_SECONDS", "90"));
  load_env_file(g_config.helper_env_file);
  set_config_value("ATRUST_HELPER_TOKEN", env_value("ATRUST_HELPER_TOKEN", g_config.token));
  set_config_value("ATRUST_USERNAME", env_value("ATRUST_USERNAME", g_config.username));
  set_config_value("ATRUST_PASSWORD", env_value("ATRUST_PASSWORD", g_config.password));
  if (g_config.port <= 0) {
    g_config.port = 54680;
  }
  if (g_config.socks_port <= 0) {
    g_config.socks_port = 1080;
  }
  if (g_config.pending_sms_ttl_seconds < 0) {
    g_config.pending_sms_ttl_seconds = 0;
  }
}

static void *load_symbol(void *handle, const char *name) {
  void *symbol = dlsym(handle, name);
  if (!symbol) {
    fprintf(stderr, "missing sdk symbol %s: %s\n", name, dlerror());
    exit(2);
  }
  return symbol;
}

static void sdk_load(void) {
  g_sdk.handle = dlopen(g_config.sdk_path, RTLD_NOW | RTLD_GLOBAL);
  if (!g_sdk.handle) {
    fprintf(stderr, "dlopen %s failed: %s\n", g_config.sdk_path, dlerror());
    exit(2);
  }
  g_sdk.initial = (atrust_initial_fn)load_symbol(g_sdk.handle, "atrust_initial");
  g_sdk.uninitial = (atrust_uninitial_fn)load_symbol(g_sdk.handle, "atrust_uninitial");
  g_sdk.free_ptr = (atrust_free_fn)load_symbol(g_sdk.handle, "atrust_free");
  g_sdk.query_status = (atrust_query_status_fn)load_symbol(g_sdk.handle, "atrust_sync_query_status");
  g_sdk.login_pwd = (atrust_login_pwd_fn)load_symbol(g_sdk.handle, "atrust_sync_login_by_pwd");
  g_sdk.fetch_sms = (atrust_fetch_sms_fn)load_symbol(g_sdk.handle, "atrust_sync_fetch_sms");
  g_sdk.login_sms = (atrust_login_sms_fn)load_symbol(g_sdk.handle, "atrust_sync_login_by_sms");
  g_sdk.logout = (atrust_logout_fn)load_symbol(g_sdk.handle, "atrust_sync_logout");
}

static int sdk_ensure_initial(void) {
  if (g_sdk.initialized) {
    return 0;
  }
  if (!g_config.server[0]) {
    return -2;
  }
  int code = g_sdk.initial(g_config.server);
  g_sdk.initialized = code == 0;
  return code;
}

static void sdk_free(void *ptr) {
  if (ptr) {
    g_sdk.free_ptr(ptr);
  }
}

static void mark_pending_sms(void) {
  g_sdk.pending_sms = 1;
  g_sdk.pending_sms_since = time(NULL);
}

static void clear_pending_sms(void) {
  g_sdk.pending_sms = 0;
  g_sdk.pending_sms_since = 0;
}

static long pending_sms_time_remaining(void) {
  if (!g_sdk.pending_sms || g_config.pending_sms_ttl_seconds <= 0) {
    return -1;
  }
  if (g_sdk.pending_sms_since <= 0) {
    g_sdk.pending_sms_since = time(NULL);
  }
  long elapsed = (long)(time(NULL) - g_sdk.pending_sms_since);
  long remaining = (long)g_config.pending_sms_ttl_seconds - elapsed;
  return remaining > 0 ? remaining : 0;
}

static void expire_pending_sms_if_needed(void) {
  if (pending_sms_time_remaining() != 0) {
    return;
  }
  clear_pending_sms();
  stop_xtunnel();
  stop_core();
  reset_socks_proxy();
}

static Status sdk_status(void) {
  expire_pending_sms_if_needed();
  Status status = {0};
  status.pending_sms = g_sdk.pending_sms;
  if (!atrust_runtime_active()) {
    return status;
  }
  int init = sdk_ensure_initial();
  if (init != 0) {
    status.sdk_code = init;
    return status;
  }
  void *out = NULL;
  int code = g_sdk.query_status(&out);
  status.sdk_code = code;
  if (code == 0 && out) {
    int32_t *fields = (int32_t *)out;
    status.user_status = fields[0];
    status.tunnel_status = fields[1];
    status.connected = status.tunnel_status == 2;
    if (status.connected) {
      ensure_socks_proxy();
    }
  }
  sdk_free(out);
  return status;
}

static off_t file_size(const char *path) {
  struct stat st;
  if (stat(path, &st) != 0) {
    return 0;
  }
  return st.st_size;
}

static int sms_log_success_since(off_t offset) {
  FILE *file = fopen(g_config.sdk_api_log, "rb");
  if (!file) {
    return 0;
  }
  if (offset > 0) {
    fseeko(file, offset, SEEK_SET);
  }
  char buffer[65537];
  size_t n = fread(buffer, 1, sizeof(buffer) - 1, file);
  buffer[n] = '\0';
  fclose(file);
  return strstr(buffer, "SMS message sent successfully") != NULL ||
         strstr(buffer, "Your verification code is still valid") != NULL ||
         strstr(buffer, "\"code\":75500401") != NULL;
}

static int contains_process(const char *needle) {
  DIR *dir = opendir("/proc");
  if (!dir) {
    return 0;
  }
  struct dirent *entry;
  while ((entry = readdir(dir))) {
    if (!isdigit((unsigned char)entry->d_name[0])) {
      continue;
    }
    char path[512];
    snprintf(path, sizeof(path), "/proc/%s/cmdline", entry->d_name);
    int fd = open(path, O_RDONLY);
    if (fd < 0) {
      continue;
    }
    char cmdline[4096];
    ssize_t n = read(fd, cmdline, sizeof(cmdline) - 1);
    close(fd);
    if (n <= 0) {
      continue;
    }
    for (ssize_t i = 0; i < n; i++) {
      if (cmdline[i] == '\0') cmdline[i] = ' ';
    }
    cmdline[n] = '\0';
    if (strstr(cmdline, needle)) {
      closedir(dir);
      return 1;
    }
  }
  closedir(dir);
  return 0;
}

static int atrust_runtime_active(void) {
  return g_sdk.pending_sms ||
         contains_process("aTrustAgent --plugin plugins/aTrustCore") ||
         contains_process("aTrustXtunnel-64");
}

static void kill_matching_processes(const char *needle) {
  DIR *dir = opendir("/proc");
  if (!dir) {
    return;
  }
  struct dirent *entry;
  pid_t self = getpid();
  while ((entry = readdir(dir))) {
    if (!isdigit((unsigned char)entry->d_name[0])) {
      continue;
    }
    pid_t pid = (pid_t)atoi(entry->d_name);
    if (pid <= 1 || pid == self) {
      continue;
    }
    char path[512];
    snprintf(path, sizeof(path), "/proc/%s/cmdline", entry->d_name);
    int fd = open(path, O_RDONLY);
    if (fd < 0) {
      continue;
    }
    char cmdline[4096];
    ssize_t n = read(fd, cmdline, sizeof(cmdline) - 1);
    close(fd);
    if (n <= 0) {
      continue;
    }
    for (ssize_t i = 0; i < n; i++) {
      if (cmdline[i] == '\0') cmdline[i] = ' ';
    }
    cmdline[n] = '\0';
    if (strstr(cmdline, needle)) {
      kill(pid, SIGTERM);
    }
  }
  closedir(dir);
}

static const char *reset_socks_proxy(void) {
  if (!contains_process(g_config.socks_bin)) {
    unlink(g_config.socks_pid_file);
    write_socks_gate_state("closed");
    return "not-running";
  }
  kill_matching_processes(g_config.socks_bin);
  unlink(g_config.socks_pid_file);
  write_socks_gate_state("closed");
  return "stopped";
}

static void write_socks_gate_state(const char *state) {
  if (!g_config.socks_gate_state_file[0]) {
    return;
  }
  char tmp[640];
  snprintf(tmp, sizeof(tmp), "%s.tmp.%ld", g_config.socks_gate_state_file, (long)getpid());
  int fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC, 0644);
  if (fd < 0) {
    return;
  }
  dprintf(fd, "%s\n", state);
  close(fd);
  rename(tmp, g_config.socks_gate_state_file);
}

static const char *ensure_socks_proxy(void) {
  if (!env_flag_enabled("ATRUST_ENABLE_SOCKS_PROXY", 1)) {
    write_socks_gate_state("closed");
    return "disabled";
  }
  if (contains_process(g_config.socks_bin)) {
    write_socks_gate_state("open");
    return "already-running";
  }
  if (access(g_config.socks_bin, X_OK) != 0) {
    write_socks_gate_state("closed");
    return "missing";
  }

  pid_t supervisor = fork();
  if (supervisor < 0) {
    write_socks_gate_state("closed");
    return "failed";
  }
  if (supervisor == 0) {
    pid_t child = fork();
    if (child < 0) {
      _exit(125);
    }
    if (child > 0) {
      int pid_fd = open(g_config.socks_pid_file, O_WRONLY | O_CREAT | O_TRUNC, 0644);
      if (pid_fd >= 0) {
        dprintf(pid_fd, "%ld\n", (long)child);
        close(pid_fd);
      }
      _exit(0);
    }

    setsid();
    int log_fd = open("/root/.atrust-lite/socks-proxy.log", O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (log_fd >= 0) {
      dup2(log_fd, STDOUT_FILENO);
      dup2(log_fd, STDERR_FILENO);
      close(log_fd);
    }
    int null_fd = open("/dev/null", O_RDONLY);
    if (null_fd >= 0) {
      dup2(null_fd, STDIN_FILENO);
      close(null_fd);
    }
    char port[16];
    snprintf(port, sizeof(port), "%d", g_config.socks_port);
    execl(g_config.socks_bin, g_config.socks_bin, "-i", g_config.socks_bind, "-p", port, (char *)NULL);
    _exit(127);
  }

  int status = 0;
  if (waitpid(supervisor, &status, 0) < 0 || !WIFEXITED(status) || WEXITSTATUS(status) != 0) {
    write_socks_gate_state("closed");
    return "failed";
  }
  for (int i = 0; i < 10; i++) {
    if (contains_process(g_config.socks_bin)) {
      write_socks_gate_state("open");
      return "started";
    }
    usleep(200000);
  }
  write_socks_gate_state("closed");
  return "failed";
}

static const char *env_flag_status(const char *name, int fallback) {
  const char *raw = getenv(name);
  if (!raw || !raw[0]) {
    return fallback ? "1" : "0";
  }
  return raw;
}

static int env_flag_enabled(const char *name, int fallback) {
  const char *raw = env_flag_status(name, fallback);
  return !(strcasecmp(raw, "0") == 0 || strcasecmp(raw, "false") == 0 ||
           strcasecmp(raw, "no") == 0 || strcasecmp(raw, "off") == 0);
}

static void configure_atrust_child(const char *log_file) {
  int fd = open(log_file, O_WRONLY | O_CREAT | O_APPEND, 0644);
  if (fd >= 0) {
    dup2(fd, STDOUT_FILENO);
    dup2(fd, STDERR_FILENO);
    close(fd);
  }
  int nullfd = open("/dev/null", O_RDONLY);
  if (nullfd >= 0) {
    dup2(nullfd, STDIN_FILENO);
    close(nullfd);
  }
  setenv("FAKE_LOGIN", "sangfor", 1);
  const char *fake_hwaddr = getenv("FAKE_HWADDR");
  if (fake_hwaddr && fake_hwaddr[0]) {
    setenv("LD_PRELOAD", "/usr/local/lib/fake-hwaddr.so /usr/local/lib/fake-getlogin.so", 1);
  } else {
    setenv("LD_PRELOAD", "/usr/local/lib/fake-getlogin.so", 1);
  }
  char ld_library_path[1200];
  snprintf(ld_library_path, sizeof(ld_library_path), "%s:%s", g_config.vpn_root, g_config.vpn_bin);
  setenv("LD_LIBRARY_PATH", ld_library_path, 1);
}

static const char *ensure_core_started(void) {
  if (!env_flag_enabled("ATRUST_ON_DEMAND_CORE", 1)) {
    return "disabled";
  }
  if (contains_process("aTrustAgent --plugin plugins/aTrustCore")) {
    return "already-running";
  }
  char agent[1024];
  snprintf(agent, sizeof(agent), "%s/aTrustAgent", g_config.vpn_bin);
  pid_t pid = fork();
  if (pid < 0) {
    return "failed";
  }
  if (pid == 0) {
    setsid();
    configure_atrust_child("/root/.atrust-lite/core-agent.log");
    execl(agent, agent, "--plugin", "plugins/aTrustCore", "--enable-http", "--enable-event-center", (char *)NULL);
    _exit(127);
  }
  for (int i = 0; i < 20; i++) {
    if (contains_process("aTrustAgent --plugin plugins/aTrustCore")) {
      return "started";
    }
    usleep(500000);
  }
  return "failed";
}

static const char *stop_core(void) {
  if (!env_flag_enabled("ATRUST_STOP_CORE_ON_DISCONNECT", 1)) {
    return "disabled";
  }
  if (!contains_process("aTrustAgent --plugin plugins/aTrustCore")) {
    return "not-running";
  }
  kill_matching_processes("aTrustAgent --plugin plugins/aTrustCore");
  return "stopped";
}

static const char *ensure_xtunnel_started(void) {
  if (!env_flag_enabled("ATRUST_ON_DEMAND_XTUNNEL", 1)) {
    return "disabled";
  }
  if (contains_process("aTrustXtunnel-64")) {
    return "already-running";
  }
  char xtunnel[1024];
  snprintf(xtunnel, sizeof(xtunnel), "%s/aTrustXtunnel-64", g_config.vpn_bin);
  pid_t pid = fork();
  if (pid < 0) {
    return "failed";
  }
  if (pid == 0) {
    setsid();
    configure_atrust_child("/root/.atrust-lite/xtunnel.log");
    execl(xtunnel, xtunnel, (char *)NULL);
    _exit(127);
  }
  for (int i = 0; i < 10; i++) {
    if (contains_process("aTrustXtunnel-64")) {
      return "started";
    }
    usleep(500000);
  }
  return "failed";
}

static const char *stop_xtunnel(void) {
  if (!env_flag_enabled("ATRUST_STOP_XTUNNEL_ON_DISCONNECT", 1)) {
    return "disabled";
  }
  if (!contains_process("aTrustXtunnel-64")) {
    return "not-running";
  }
  kill_matching_processes("aTrustXtunnel-64");
  return "stopped";
}

static int signal_connected_hook(void) {
  if (!g_config.connected_signal_file[0]) {
    return 0;
  }
  int fd = open(g_config.connected_signal_file, O_WRONLY | O_CREAT | O_APPEND, 0644);
  if (fd < 0) {
    return 0;
  }
  char line[64];
  snprintf(line, sizeof(line), "%ld connected\n", (long)time(NULL));
  write(fd, line, strlen(line));
  close(fd);
  utime(g_config.connected_signal_file, NULL);
  return 1;
}

static Status wait_for_connected(void) {
  for (int i = 0; i < 12; i++) {
    Status current = sdk_status();
    if (current.connected) {
      return current;
    }
    sleep(1);
  }
  return sdk_status();
}

static void status_json(char *out, size_t size, Status st) {
  const char *state = st.connected ? "connected" : "disconnected";
  const char *message = st.connected ? "aTrust connected" : "aTrust disconnected";
  long pending_expires_in = pending_sms_time_remaining();
  snprintf(out, size,
           "{\"status\":\"%s\",\"message\":\"%s\",\"sdkCode\":%d,\"connected\":%s,"
           "\"pendingSms\":%s,\"pendingSmsExpiresIn\":%ld,\"userStatus\":%d,\"tunnelStatus\":%d}",
           state, message, st.sdk_code, st.connected ? "true" : "false",
           st.pending_sms ? "true" : "false", pending_expires_in, st.user_status, st.tunnel_status);
}

static void failed_json(char *out, size_t size, const char *message, const char *error, int sdk_code) {
  snprintf(out, size, "{\"status\":\"failed\",\"message\":\"%s\",\"error\":\"%s\",\"sdkCode\":%d}",
           message, error, sdk_code);
}

static void connect_json(char *out, size_t size) {
  if (!g_config.server[0]) {
    failed_json(out, size, "aTrust server is not configured", "missing-server", 0);
    return;
  }
  if (!g_config.username[0] || !g_config.password[0]) {
    failed_json(out, size, "aTrust credentials are not configured", "missing-credentials", 0);
    return;
  }
  const char *core = ensure_core_started();
  if (strcmp(core, "failed") == 0) {
    failed_json(out, size, "aTrust core failed to start", "core-start-failed", 0);
    return;
  }
  Status current = sdk_status();
  if (current.connected) {
    ensure_socks_proxy();
    signal_connected_hook();
    status_json(out, size, current);
    return;
  }
  if (g_sdk.pending_sms) {
    long pending_expires_in = pending_sms_time_remaining();
    snprintf(out, size,
             "{\"status\":\"sms_required\",\"message\":\"SMS verification code already pending\","
             "\"blocker\":\"sms-code-required\",\"sdkCode\":%d,\"nextAuth\":%d,"
             "\"pendingSms\":true,\"pendingSmsExpiresIn\":%ld}",
             current.sdk_code, AUTH_SMS, pending_expires_in);
    return;
  }

  char candidates[2][640];
  int candidate_count = 0;
  if (strchr(g_config.username, '@')) {
    copy_string(candidates[candidate_count++], sizeof(candidates[0]), g_config.username);
  } else if (g_config.domain[0]) {
    snprintf(candidates[candidate_count++], sizeof(candidates[0]), "%s@%s", g_config.username, g_config.domain);
    copy_string(candidates[candidate_count++], sizeof(candidates[0]), g_config.username);
  } else {
    copy_string(candidates[candidate_count++], sizeof(candidates[0]), g_config.username);
  }

  int last_code = 0;
  int last_next_auth = 0;
  for (int i = 0; i < candidate_count; i++) {
    int next_auth = 0;
    void *data = NULL;
    int code = g_sdk.login_pwd(candidates[i], g_config.password, 1, &next_auth, &data);
    last_code = code;
    last_next_auth = next_auth;
    g_sdk.last_next_auth = next_auth;
    if (code == 0 && next_auth == AUTH_SMS) {
      off_t offset = file_size(g_config.sdk_api_log);
      void *sms_data = NULL;
      int sms_code = g_sdk.fetch_sms(&sms_data);
      sdk_free(sms_data);
      sdk_free(data);
      if (sms_code == 0 || sms_log_success_since(offset)) {
        mark_pending_sms();
        long pending_expires_in = pending_sms_time_remaining();
        snprintf(out, size,
                 "{\"status\":\"sms_required\",\"message\":\"SMS verification code sent\","
                 "\"blocker\":\"sms-code-required\",\"sdkCode\":%d,\"nextAuth\":%d,"
                 "\"pendingSms\":true,\"pendingSmsExpiresIn\":%ld,"
                 "\"auth\":{\"sdkCode\":%d,\"nextAuth\":%d,\"candidate\":%d}}",
                 sms_code, AUTH_SMS, pending_expires_in, code, next_auth, i);
        return;
      }
      failed_json(out, size, "aTrust SDK failed to request SMS verification code", "sms-fetch-failed", sms_code);
      return;
    }
    sdk_free(data);
    if (code == 0 && next_auth == AUTH_OK) {
      const char *xtunnel = ensure_xtunnel_started();
      Status connected = wait_for_connected();
      if (connected.connected) {
        clear_pending_sms();
        const char *socks = ensure_socks_proxy();
        signal_connected_hook();
        snprintf(out, size,
                 "{\"status\":\"connected\",\"message\":\"aTrust connected\",\"sdkCode\":%d,"
                 "\"connected\":true,\"pendingSms\":false,\"userStatus\":%d,\"tunnelStatus\":%d,"
                 "\"xtunnel\":{\"status\":\"%s\"},\"socks\":{\"status\":\"%s\"}}",
                 connected.sdk_code, connected.user_status, connected.tunnel_status, xtunnel, socks);
        return;
      }
      snprintf(out, size,
               "{\"status\":\"failed\",\"message\":\"aTrust password login returned OK but tunnel did not connect\","
               "\"connected\":false,\"userStatus\":%d,\"tunnelStatus\":%d,\"xtunnel\":{\"status\":\"%s\"}}",
               connected.user_status, connected.tunnel_status, xtunnel);
      return;
    }
  }
  snprintf(out, size,
           "{\"status\":\"failed\",\"message\":\"aTrust password login failed\","
           "\"error\":\"password-login-failed\",\"sdkCode\":%d,\"nextAuth\":%d}",
           last_code, last_next_auth);
}

static void submit_sms_json(const char *code, char *out, size_t size) {
  if (!g_config.server[0]) {
    failed_json(out, size, "aTrust server is not configured", "missing-server", 0);
    return;
  }
  if (!code || strlen(code) < 4 || strlen(code) > 8) {
    failed_json(out, size, "SMS code must be 4 to 8 digits", "invalid-sms-code", 0);
    return;
  }
  for (const char *p = code; *p; p++) {
    if (!isdigit((unsigned char)*p)) {
      failed_json(out, size, "SMS code must be 4 to 8 digits", "invalid-sms-code", 0);
      return;
    }
  }
  Status current = sdk_status();
  if (current.connected) {
    ensure_socks_proxy();
    signal_connected_hook();
    status_json(out, size, current);
    return;
  }
  if (!g_sdk.pending_sms) {
    snprintf(out, size,
             "{\"status\":\"blocked\",\"message\":\"aTrust SMS session expired; request a new SMS code\","
             "\"blocker\":\"sms-session-expired\",\"sdkCode\":%d,\"connected\":false,"
             "\"pendingSms\":false,\"userStatus\":%d,\"tunnelStatus\":%d}",
             current.sdk_code, current.user_status, current.tunnel_status);
    return;
  }
  const char *core = ensure_core_started();
  if (strcmp(core, "failed") == 0) {
    failed_json(out, size, "aTrust core failed to start", "core-start-failed", 0);
    return;
  }
  int next_auth = 0;
  void *data = NULL;
  int sdk_code = g_sdk.login_sms(code, &next_auth, &data);
  sdk_free(data);
  g_sdk.last_next_auth = next_auth;
  if (sdk_code != 0) {
    long pending_expires_in = pending_sms_time_remaining();
    snprintf(out, size, "{\"status\":\"failed\",\"message\":\"aTrust SMS verification failed\","
                        "\"error\":\"sms-login-failed\",\"sdkCode\":%d,\"nextAuth\":%d,"
                        "\"pendingSms\":true,\"pendingSmsExpiresIn\":%ld}",
             sdk_code, next_auth, pending_expires_in);
    return;
  }
  if (next_auth == AUTH_OK) {
    const char *xtunnel = ensure_xtunnel_started();
    Status connected = wait_for_connected();
    if (connected.connected) {
      clear_pending_sms();
      const char *socks = ensure_socks_proxy();
      signal_connected_hook();
      snprintf(out, size,
               "{\"status\":\"connected\",\"message\":\"aTrust connected\",\"sdkCode\":%d,"
               "\"connected\":true,\"pendingSms\":false,\"userStatus\":%d,\"tunnelStatus\":%d,"
               "\"xtunnel\":{\"status\":\"%s\"},\"socks\":{\"status\":\"%s\"}}",
               connected.sdk_code, connected.user_status, connected.tunnel_status, xtunnel, socks);
      return;
    }
    snprintf(out, size,
             "{\"status\":\"failed\",\"message\":\"aTrust SMS verification succeeded but tunnel did not connect\","
             "\"connected\":false,\"userStatus\":%d,\"tunnelStatus\":%d,\"xtunnel\":{\"status\":\"%s\"}}",
             connected.user_status, connected.tunnel_status, xtunnel);
    return;
  }
  if (next_auth == AUTH_SMS) {
    mark_pending_sms();
    long pending_expires_in = pending_sms_time_remaining();
    snprintf(out, size, "{\"status\":\"sms_required\",\"message\":\"aTrust still requires SMS verification\","
                        "\"blocker\":\"sms-code-required\",\"sdkCode\":%d,\"nextAuth\":%d,"
                        "\"pendingSms\":true,\"pendingSmsExpiresIn\":%ld}",
             sdk_code, next_auth, pending_expires_in);
    return;
  }
  snprintf(out, size, "{\"status\":\"blocked\",\"message\":\"aTrust requires an unsupported secondary authentication method\","
                      "\"blocker\":\"unsupported-secondary-auth\",\"sdkCode\":%d,\"nextAuth\":%d}",
           sdk_code, next_auth);
}

static void disconnect_json(char *out, size_t size) {
  Status before = sdk_status();
  if (!before.connected && !contains_process("aTrustAgent --plugin plugins/aTrustCore") &&
      !contains_process("aTrustXtunnel-64")) {
    clear_pending_sms();
    reset_socks_proxy();
    snprintf(out, size,
             "{\"status\":\"disconnected\",\"message\":\"aTrust disconnected\","
             "\"sdkCode\":%d,\"connected\":false,\"pendingSms\":false,"
             "\"userStatus\":%d,\"tunnelStatus\":%d,"
             "\"core\":{\"status\":\"not-running\"},\"xtunnel\":{\"status\":\"not-running\"}}",
             before.sdk_code, before.user_status, before.tunnel_status);
    return;
  }
  int init = sdk_ensure_initial();
  if (init != 0) {
    failed_json(out, size, "aTrust SDK initialization failed", "sdk-initial-failed", init);
    return;
  }
  int code = g_sdk.logout();
  if (code != 0) {
    failed_json(out, size, "aTrust logout failed", "logout-failed", code);
    return;
  }
  for (int i = 0; i < 8; i++) {
    Status current = sdk_status();
    if (!current.connected) {
      clear_pending_sms();
      const char *xtunnel = stop_xtunnel();
      const char *core = stop_core();
      reset_socks_proxy();
      snprintf(out, size, "{\"status\":\"disconnected\",\"message\":\"aTrust disconnected\","
                          "\"sdkCode\":%d,\"connected\":false,\"pendingSms\":false,"
                          "\"userStatus\":%d,\"tunnelStatus\":%d,"
                          "\"core\":{\"status\":\"%s\"},\"xtunnel\":{\"status\":\"%s\"}}",
               code, current.user_status, current.tunnel_status, core, xtunnel);
      return;
    }
    sleep(1);
  }
  failed_json(out, size, "aTrust disconnect could not be verified", "disconnect-unverified", code);
}

static int authorized(const char *headers) {
  if (!g_config.token[0]) {
    return 1;
  }
  const char *needle = "Authorization:";
  const char *pos = strcasestr(headers, needle);
  if (!pos) {
    return 0;
  }
  pos += strlen(needle);
  while (*pos == ' ' || *pos == '\t') pos++;
  char expected[640];
  snprintf(expected, sizeof(expected), "Bearer %s", g_config.token);
  return strncmp(pos, expected, strlen(expected)) == 0;
}

static int content_length(const char *headers) {
  const char *pos = strcasestr(headers, "Content-Length:");
  if (!pos) {
    return 0;
  }
  pos += strlen("Content-Length:");
  while (*pos == ' ' || *pos == '\t') pos++;
  return atoi(pos);
}

static void extract_sms_code(const char *body, char *out, size_t size) {
  out[0] = '\0';
  const char *pos = strstr(body, "smsCode");
  if (!pos) {
    return;
  }
  pos = strchr(pos, ':');
  if (!pos) {
    return;
  }
  pos++;
  while (*pos && !isdigit((unsigned char)*pos)) pos++;
  size_t n = 0;
  while (isdigit((unsigned char)*pos) && n + 1 < size) {
    out[n++] = *pos++;
  }
  out[n] = '\0';
}

static void send_response(int fd, int status, const char *body) {
  const char *label = status == 200 ? "OK" : status == 401 ? "Unauthorized" : status == 404 ? "Not Found" : "Bad Request";
  dprintf(fd,
          "HTTP/1.1 %d %s\r\n"
          "Content-Type: application/json; charset=utf-8\r\n"
          "Content-Length: %zu\r\n"
          "Connection: close\r\n\r\n%s",
          status, label, strlen(body), body);
}

static void handle_client(int fd) {
  char request[16384];
  ssize_t total = 0;
  ssize_t n;
  while (total < (ssize_t)sizeof(request) - 1) {
    n = recv(fd, request + total, sizeof(request) - 1 - total, 0);
    if (n <= 0) {
      return;
    }
    total += n;
    request[total] = '\0';
    if (strstr(request, "\r\n\r\n")) {
      int length = content_length(request);
      char *body = strstr(request, "\r\n\r\n") + 4;
      ssize_t have = total - (body - request);
      while (have < length && total < (ssize_t)sizeof(request) - 1) {
        n = recv(fd, request + total, sizeof(request) - 1 - total, 0);
        if (n <= 0) break;
        total += n;
        request[total] = '\0';
        have += n;
      }
      break;
    }
  }

  char method[16] = {0};
  char path[256] = {0};
  sscanf(request, "%15s %255s", method, path);
  char *body = strstr(request, "\r\n\r\n");
  body = body ? body + 4 : request + total;

  char response[8192];
  if (strcmp(path, "/healthz") == 0 && strcmp(method, "GET") == 0) {
    send_response(fd, 200, "{\"status\":\"ok\"}");
    return;
  }
  load_env_file(g_config.helper_env_file);
  if (!authorized(request)) {
    send_response(fd, 401, "{\"error\":\"unauthorized\"}");
    return;
  }
  if (strcmp(path, "/status") == 0 && strcmp(method, "GET") == 0) {
    status_json(response, sizeof(response), sdk_status());
    send_response(fd, 200, response);
    return;
  }
  if (strcmp(path, "/connect") == 0 && strcmp(method, "POST") == 0) {
    connect_json(response, sizeof(response));
    send_response(fd, 200, response);
    return;
  }
  if (strcmp(path, "/submit-sms") == 0 && strcmp(method, "POST") == 0) {
    char code[16];
    extract_sms_code(body, code, sizeof(code));
    submit_sms_json(code, response, sizeof(response));
    send_response(fd, 200, response);
    return;
  }
  if (strcmp(path, "/disconnect") == 0 && strcmp(method, "POST") == 0) {
    disconnect_json(response, sizeof(response));
    send_response(fd, 200, response);
    return;
  }
  send_response(fd, 404, "{\"error\":\"not found\"}");
}

static int serve_forever(void) {
  int server_fd = socket(AF_INET, SOCK_STREAM, 0);
  if (server_fd < 0) {
    perror("socket");
    return 1;
  }
  int yes = 1;
  setsockopt(server_fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
  struct sockaddr_in addr;
  memset(&addr, 0, sizeof(addr));
  addr.sin_family = AF_INET;
  addr.sin_port = htons((uint16_t)g_config.port);
  if (inet_pton(AF_INET, g_config.bind_addr, &addr.sin_addr) != 1) {
    addr.sin_addr.s_addr = htonl(INADDR_ANY);
  }
  if (bind(server_fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
    perror("bind");
    close(server_fd);
    return 1;
  }
  if (listen(server_fd, 16) != 0) {
    perror("listen");
    close(server_fd);
    return 1;
  }
  fprintf(stderr, "atrust sdk helper listening on %s:%d\n", g_config.bind_addr, g_config.port);
  while (1) {
    expire_pending_sms_if_needed();

    fd_set readfds;
    FD_ZERO(&readfds);
    FD_SET(server_fd, &readfds);

    struct timeval timeout;
    struct timeval *timeout_ptr = NULL;
    long remaining = pending_sms_time_remaining();
    if (remaining >= 0) {
      timeout.tv_sec = remaining > 0 ? remaining : 1;
      timeout.tv_usec = 0;
      timeout_ptr = &timeout;
    }

    int ready = select(server_fd + 1, &readfds, NULL, NULL, timeout_ptr);
    if (ready < 0) {
      if (errno == EINTR) continue;
      perror("select");
      continue;
    }
    if (ready == 0) {
      continue;
    }

    int client_fd = accept(server_fd, NULL, NULL);
    if (client_fd < 0) {
      if (errno == EINTR) continue;
      perror("accept");
      continue;
    }
    handle_client(client_fd);
    close(client_fd);
    while (waitpid(-1, NULL, WNOHANG) > 0) {}
  }
  return 0;
}

int main(int argc, char **argv) {
  load_config();
  sdk_load();
  const char *mode = argc > 1 ? argv[1] : "serve";
  char output[8192];
  if (strcmp(mode, "serve") == 0) {
    return serve_forever();
  }
  load_env_file(g_config.helper_env_file);
  if (strcmp(mode, "status") == 0) {
    status_json(output, sizeof(output), sdk_status());
    puts(output);
    return 0;
  }
  if (strcmp(mode, "connect") == 0) {
    connect_json(output, sizeof(output));
    puts(output);
    return 0;
  }
  if (strcmp(mode, "disconnect") == 0) {
    disconnect_json(output, sizeof(output));
    puts(output);
    return 0;
  }
  fprintf(stderr, "unsupported mode %s\n", mode);
  return 2;
}
