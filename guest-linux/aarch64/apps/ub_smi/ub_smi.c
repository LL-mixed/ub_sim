/* SPDX-License-Identifier: MIT
 * Read-only UB node and SuperPoD inspection, independent of simulator APIs.
 */
#define _POSIX_C_SOURCE 200809L
#define _XOPEN_SOURCE 700
#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <glob.h>
#include <getopt.h>
#include <locale.h>
#include <inttypes.h>
#include <ifaddrs.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <limits.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include <wchar.h>

#define TEXT_LIMIT (1024 * 1024)
#define ITEM_LIMIT 16384
#define SIM_CONFIG "/etc/ub-smi"
#define LEGACY_SIM_CONFIG "/etc/ub-inspect"

struct kv { char *key, *value; };
struct fields { struct kv *items; size_t count; };
struct device {
    char *name, *source;
    struct fields attrs;
    struct device *ports;
    size_t nports;
};
struct node {
    char *id, *name, *slot, *role, *guid, *eid;
    struct fields config;
};
struct edge {
    int a, b, available, observed;
    char *ap, *bp, *asocket, *bsocket, *ainterface, *binterface;
    char *id, *source;
};
struct capture { char *name, *output, *status, *source; };
struct memory_window {
    const struct device *entity;
    char *decoder;
    uint64_t cacheable_bytes, noncacheable_bytes;
};
struct memory_regions { size_t count; uint64_t bytes; };
struct report {
    struct fields host, tools, services;
    struct device *entities, *urma, *net;
    size_t nentities, nurma, nnet;
    struct device *pools;
    size_t npools;
    struct memory_window *windows;
    size_t nwindows;
    struct fields obmm_parameters;
    struct memory_regions exported, imported;
    const char *region_status;
    struct node *nodes;
    size_t nnodes;
    struct edge *edges;
    size_t nedges;
    struct capture *captures;
    size_t ncaptures;
    char **notes;
    size_t nnotes;
    char *local_id, *identity_source, *fabric_source, *coverage;
    char timestamp[40];
};
static struct report report;
static const char *root = "", *topology_option, *node_option;
static char *root_owned;
static bool offline, no_exec, details, json;
static int timeout_ms = 2000;
static bool port_number(const char *s);

static void die(const char *message)
{
    fprintf(stderr, "ub-smi: %s\n", message);
    exit(2);
}

static void *resize(void *ptr, size_t count, size_t size)
{
    if (count > ITEM_LIMIT || (size && count > SIZE_MAX / size))
        die("input exceeds collection limit");
    void *p = realloc(ptr, count * size);
    if (!p && count) die("out of memory");
    return p;
}

static char *copy(const char *s)
{
    char *p = strdup(s ? s : "");
    if (!p) die("out of memory");
    return p;
}

static void replace(char **dest, const char *value)
{
    free(*dest);
    *dest = copy(value);
}

static char *trim(char *s)
{
    while (isspace((unsigned char)*s)) s++;
    size_t n = strlen(s);
    while (n && isspace((unsigned char)s[n - 1])) s[--n] = 0;
    return s;
}

static const char *value(const struct fields *f, const char *key)
{
    for (size_t i = 0; i < f->count; i++)
        if (!strcmp(f->items[i].key, key)) return f->items[i].value;
    return NULL;
}

static const char *known(const char *s) { return s && *s ? s : "unknown"; }

static void put(struct fields *f, const char *key, const char *s)
{
    if (!s || !*s) return;
    for (size_t i = 0; i < f->count; i++) {
        if (!strcmp(f->items[i].key, key)) {
            replace(&f->items[i].value, s);
            return;
        }
    }
    f->items = resize(f->items, f->count + 1, sizeof(*f->items));
    f->items[f->count++] = (struct kv){copy(key), copy(s)};
}

static void note(const char *s)
{
    for (size_t i = 0; i < report.nnotes; i++)
        if (!strcmp(s, report.notes[i])) return;
    report.notes = resize(report.notes, report.nnotes + 1, sizeof(char *));
    report.notes[report.nnotes++] = copy(s);
}

static bool path_for(char *path, size_t size, const char *relative)
{
    if (snprintf(path, size, "%s%s", root, relative) >= (int)size)
        die("path is too long");
    if (offline) {
        char resolved[PATH_MAX];
        if (!realpath(path, resolved)) return false;
        size_t n = strlen(root);
        if (strncmp(root, resolved, n) ||
            (n > 1 && resolved[n] && resolved[n] != '/')) {
            note("Offline capture contains an external symlink; copy the referenced sysfs files into the capture.");
            return false;
        }
    }
    return true;
}

static char *read_path(const char *path)
{
    FILE *f = fopen(path, "r");
    if (!f) {
        if (errno == EACCES) note("Some attributes are unreadable; check sysfs permissions or run with an account allowed to read UB status.");
        return NULL;
    }
    char *text = malloc(TEXT_LIMIT + 1);
    if (!text) die("out of memory");
    size_t n = fread(text, 1, TEXT_LIMIT, f);
    bool invalid = ferror(f) || (n == TEXT_LIMIT && fgetc(f) != EOF);
    fclose(f);
    if (invalid) {
        free(text);
        note("An input could not be read completely; check permissions and input size.");
        return NULL;
    }
    text[n] = 0;
    if (memchr(text, 0, n)) { free(text); return NULL; }
    char *result = copy(trim(text));
    free(text);
    return result;
}

static char *read_file(const char *relative)
{
    char path[PATH_MAX];
    return path_for(path, sizeof(path), relative) ? read_path(path) : NULL;
}

static void read_attr(struct fields *f, const char *base, const char *key)
{
    char path[PATH_MAX];
    if (snprintf(path, sizeof(path), "%s/%s", base, key) >= (int)sizeof(path))
        die("attribute path is too long");
    char *s = read_file(path);
    if (s) { put(f, key, s); free(s); }
}

static int name_compare(const void *a, const void *b)
{
    return strcmp(*(char * const *)a, *(char * const *)b);
}

static char **children(const char *base, size_t *count)
{
    char path[PATH_MAX];
    *count = 0;
    if (!path_for(path, sizeof(path), base)) return NULL;
    DIR *dir = opendir(path);
    if (!dir) return NULL;
    char **names = NULL;
    struct dirent *entry;
    while ((entry = readdir(dir))) {
        if (entry->d_name[0] == '.') continue;
        names = resize(names, *count + 1, sizeof(char *));
        names[(*count)++] = copy(entry->d_name);
    }
    closedir(dir);
    if (*count) qsort(names, *count, sizeof(char *), name_compare);
    return names;
}

static struct device *add_device(struct device **devices, size_t *count,
                                 const char *name, const char *source)
{
    *devices = resize(*devices, *count + 1, sizeof(**devices));
    struct device *d = &(*devices)[(*count)++];
    memset(d, 0, sizeof(*d));
    d->name = copy(name);
    d->source = copy(source);
    return d;
}

static bool numbered(const char *s, const char *prefix)
{
    size_t n = strlen(prefix);
    if (strncmp(s, prefix, n) || !isdigit((unsigned char)s[n])) return false;
    for (s += n; *s; s++) if (!isdigit((unsigned char)*s)) return false;
    return true;
}

static void collect_host(void)
{
    const char *paths[] = {"/proc/sys/kernel/hostname", "/proc/sys/kernel/osrelease",
        "/proc/sys/kernel/ostype", "/sys/devices/system/cpu/online", NULL};
    const char *keys[] = {"hostname", "kernel", "kernel_type", "online_cpus"};
    for (size_t i = 0; paths[i]; i++) {
        char *s = read_file(paths[i]);
        put(&report.host, keys[i], s);
        free(s);
    }
    char *s = read_file("/etc/os-release"), *save = NULL;
    if (s) {
        for (char *line = strtok_r(s, "\n", &save); line;
             line = strtok_r(NULL, "\n", &save)) {
            if (strncmp(line, "PRETTY_NAME=", 12)) continue;
            char *v = trim(line + 12);
            size_t n = strlen(v);
            if (n >= 2 && (v[0] == '"' || v[0] == '\'') && v[n - 1] == v[0]) {
                v[n - 1] = 0;
                v++;
            }
            put(&report.host, "os", v);
        }
        free(s);
    }
    s = read_file("/proc/meminfo");
    if (s) {
        for (char *line = strtok_r(s, "\n", &save); line;
             line = strtok_r(NULL, "\n", &save)) {
            char *colon = strchr(line, ':');
            if (!colon) continue;
            *colon = 0;
            if (!strcmp(line, "MemTotal")) put(&report.host, "memory_total", trim(colon + 1));
            if (!strcmp(line, "MemAvailable")) put(&report.host, "memory_available", trim(colon + 1));
        }
        free(s);
    }
    s = read_file("/proc/cpuinfo");
    if (s) {
        unsigned count = 0;
        for (char *line = strtok_r(s, "\n", &save); line;
             line = strtok_r(NULL, "\n", &save)) {
            char *colon = strchr(line, ':');
            if (!colon) continue;
            *colon = 0;
            char *key = trim(line), *v = trim(colon + 1);
            if (!strcmp(key, "processor")) count++;
            if (!strcmp(key, "model name") || !strcmp(key, "CPU part"))
                put(&report.host, "cpu_model", v);
            if (!strcmp(key, "Features") || !strcmp(key, "flags"))
                put(&report.host, "cpu_features", v);
        }
        if (count) {
            char n[32];
            snprintf(n, sizeof(n), "%u", count);
            put(&report.host, "logical_cpus", n);
        }
        free(s);
    }
    read_attr(&report.host, "/sys/devices/system/node", "online");
    const char *memory_keys[] = {"memory_total", "memory_available"};
    const char *display_keys[] = {"memory_total_display", "memory_available_display"};
    for (size_t i = 0; i < 2; i++) {
        const char *v = value(&report.host, memory_keys[i]);
        unsigned long long kb;
        char unit[8], extra;
        if (v && sscanf(v, "%llu %7s %c", &kb, unit, &extra) == 2 && !strcmp(unit, "kB")) {
            char display[64];
            snprintf(display, sizeof(display), "%.2f GiB", (double)kb / 1048576.0);
            put(&report.host, display_keys[i], display);
        }
    }
}

static void collect_devices(const char *base, struct device **devices, size_t *count,
                            const char *const *keys, const char *const *port_keys)
{
    size_t n = 0;
    char **names = children(base, &n);
    for (size_t i = 0; i < n; i++) {
        char path[PATH_MAX];
        if (snprintf(path, sizeof(path), "%s/%s", base, names[i]) >= (int)sizeof(path))
            die("device path is too long");
        char checked[PATH_MAX];
        if (!path_for(checked, sizeof(checked), path)) { free(names[i]); continue; }
        struct device *d = add_device(devices, count, names[i], path);
        for (size_t k = 0; keys[k]; k++) read_attr(&d->attrs, path, keys[k]);
        char driver[PATH_MAX], full[PATH_MAX], target[PATH_MAX];
        if (snprintf(driver, sizeof(driver), "%s/driver", path) >= (int)sizeof(driver))
            die("driver path is too long");
        /* Reading a link's name does not follow an offline symlink. */
        if (snprintf(full, sizeof(full), "%s%s", root, driver) >= (int)sizeof(full))
            die("driver path is too long");
        ssize_t len = readlink(full, target, sizeof(target) - 1);
        if (len > 0) {
            target[len] = 0;
            const char *slash = strrchr(target, '/');
            put(&d->attrs, "bound_driver", slash ? slash + 1 : target);
        }
        size_t np = 0;
        char **ports = children(path, &np);
        for (size_t p = 0; p < np; p++) {
            if (numbered(ports[p], "port")) {
                char pp[PATH_MAX];
                if (snprintf(pp, sizeof(pp), "%s/%s", path, ports[p]) >= (int)sizeof(pp))
                    die("port path is too long");
                struct device *port = add_device(&d->ports, &d->nports, ports[p], pp);
                for (size_t k = 0; port_keys[k]; k++) read_attr(&port->attrs, pp, port_keys[k]);
            }
            free(ports[p]);
        }
        free(ports);
        free(names[i]);
    }
    free(names);
}

static void collect_sysfs(void)
{
    static const char *const entity_keys[] = {"guid", "primary_cna", "entity_idx",
        "eid", "tid", "ubc", "primary_entity", "instance", "upi", "numa", "type",
        "vendor", "device", "class_code", "direct_link", "mem_windows", NULL};
    static const char *const port_keys[] = {"linkup", "cna", "boundary", "neighbor",
        "neighbor_guid", "neighbor_port_idx", NULL};
    static const char *const urma_keys[] = {"guid", "ubdev", "driver_name", "net_dev",
        "transport_type", "trans_mode", "port_count", "feature", "atomic_feat",
        "max_jetty", "max_jfc", "max_jfs", "max_jfr", "max_msg_size", "max_read_size",
        "max_write_size", "page_size_cap", "max_eid_cnt", "virtualization", NULL};
    static const char *const urma_ports[] = {"state", "max_mtu", "active_mtu",
        "active_width", "active_speed", NULL};
    static const char *const net_keys[] = {"operstate", "carrier", "mtu", "address",
        "query_ipourma_stats", NULL};
    static const char *const no_ports[] = {NULL};
    collect_devices("/sys/bus/ub/devices", &report.entities, &report.nentities,
                    entity_keys, port_keys);
    collect_devices("/sys/class/ubcore", &report.urma, &report.nurma,
                    urma_keys, urma_ports);
    /* The ubcore control cdev shares this class with actual URMA devices. */
    size_t providers = 0;
    for (size_t i = 0; i < report.nurma; i++) {
        struct device *d = &report.urma[i];
        if (!d->attrs.count && !d->nports) {
            free(d->name); free(d->source);
            continue;
        }
        if (providers != i) report.urma[providers] = *d;
        providers++;
    }
    report.nurma = providers;
    for (size_t i = 0; i < report.nurma; i++) {
        struct device *d = &report.urma[i];
        char base[PATH_MAX];
        if (snprintf(base, sizeof(base), "%s/eids", d->source) >= (int)sizeof(base))
            die("EID path is too long");
        size_t n = 0;
        char **names = children(base, &n);
        for (size_t e = 0; e < n; e++) {
            if (numbered(names[e], "eid")) {
                char key[512], path[PATH_MAX];
                if (snprintf(key, sizeof(key), "eids/%s", names[e]) >= (int)sizeof(key) ||
                    snprintf(path, sizeof(path), "%s/%s", base, names[e]) >= (int)sizeof(path))
                    die("EID attribute path is too long");
                char *s = read_file(path);
                put(&d->attrs, key, s);
                free(s);
            }
            free(names[e]);
        }
        free(names);
    }
    collect_devices("/sys/class/net", &report.net, &report.nnet, net_keys, no_ports);
    char path[PATH_MAX];
    put(&report.host, "obmm_device", path_for(path, sizeof(path), "/dev/obmm") &&
        access(path, F_OK) == 0 ? "present" : "not-observed");
    put(&report.host, "async_device", path_for(path, sizeof(path), "/dev/linqu_ub") &&
        access(path, F_OK) == 0 ? "present" : "not-observed");
    read_attr(&report.host, "/sys/bus/ub", "cluster");
}

static void decode_urma_ports(void)
{
    static const char *const speeds[] = {"10 Mb/s", "100 Mb/s", "1 Gb/s", "2.5 Gb/s",
        "5 Gb/s", "10 Gb/s", "14 Gb/s", "25 Gb/s", "40 Gb/s", "50 Gb/s",
        "100 Gb/s", "200 Gb/s", "400 Gb/s", "800 Gb/s"};
    static const char *const states[] = {"NOP", "DOWN", "INIT", "ARMED", "ACTIVE", "ACTIVE_DEFER"};
    for (size_t i = 0; i < report.nurma; i++) {
        for (size_t p = 0; p < report.urma[i].nports; p++) {
            struct fields *a = &report.urma[i].ports[p].attrs;
            const char *s = value(a, "active_speed");
            if (s && port_number(s) && strtoul(s, NULL, 10) < sizeof(speeds) / sizeof(*speeds))
                put(a, "active_speed_label", speeds[strtoul(s, NULL, 10)]);
            s = value(a, "state");
            if (s && port_number(s) && strtoul(s, NULL, 10) < sizeof(states) / sizeof(*states))
                put(a, "state_label", states[strtoul(s, NULL, 10)]);
            s = value(a, "active_mtu");
            if (s && port_number(s)) {
                unsigned long n = strtoul(s, NULL, 10);
                if (n >= 1 && n <= 6) {
                    char bytes[32];
                    snprintf(bytes, sizeof(bytes), "%lu", 128UL << n);
                    put(a, "active_mtu_bytes", bytes);
                }
            }
            s = value(a, "active_width");
            if (s && port_number(s)) {
                unsigned long n = strtoul(s, NULL, 10);
                if (n && n <= 32 && !(n & (n - 1))) {
                    char width[16];
                    snprintf(width, sizeof(width), "x%lu", n);
                    put(a, "active_width_label", width);
                }
            }
        }
    }
}

static void collect_live_addresses(void)
{
    if (offline) return;
    struct ifaddrs *addresses = NULL;
    if (getifaddrs(&addresses)) return;
    for (struct ifaddrs *a = addresses; a; a = a->ifa_next) {
        if (!a->ifa_addr) continue;
        int family = a->ifa_addr->sa_family;
        if (family != AF_INET && family != AF_INET6) continue;
        const void *bytes = family == AF_INET ?
            (const void *)&((struct sockaddr_in *)a->ifa_addr)->sin_addr :
            (const void *)&((struct sockaddr_in6 *)a->ifa_addr)->sin6_addr;
        char address[INET6_ADDRSTRLEN];
        if (!inet_ntop(family, bytes, address, sizeof(address))) continue;
        struct device *d = NULL;
        for (size_t i = 0; i < report.nnet; i++)
            if (!strcmp(report.net[i].name, a->ifa_name)) d = &report.net[i];
        if (!d) d = add_device(&report.net, &report.nnet, a->ifa_name, "getifaddrs");
        const char *key = family == AF_INET ? "ipv4" : "ipv6";
        const char *old = value(&d->attrs, key);
        size_t size = (old ? strlen(old) : 0) + strlen(address) + 3;
        char *joined = malloc(size);
        if (!joined) die("out of memory");
        snprintf(joined, size, "%s%s%s", old ? old : "", old ? ", " : "", address);
        put(&d->attrs, key, joined); put(&d->attrs, "address_source", "getifaddrs");
        free(joined);
    }
    freeifaddrs(addresses);
}

static int find_node(const char *id)
{
    for (size_t i = 0; i < report.nnodes; i++)
        if (!strcmp(id, report.nodes[i].id)) return (int)i;
    return -1;
}

static int add_node(const char *id)
{
    int old = find_node(id);
    if (old >= 0) return old;
    report.nodes = resize(report.nodes, report.nnodes + 1, sizeof(*report.nodes));
    struct node *n = &report.nodes[report.nnodes];
    memset(n, 0, sizeof(*n));
    n->id = copy(id);
    n->name = copy(id);
    return (int)report.nnodes++;
}

static struct edge *add_edge(int a, int b, const char *ap, const char *bp,
                              int available, const char *source)
{
    report.edges = resize(report.edges, report.nedges + 1, sizeof(*report.edges));
    struct edge *e = &report.edges[report.nedges++];
    memset(e, 0, sizeof(*e));
    e->a = a; e->b = b; e->available = available; e->observed = -1;
    e->ap = copy(ap); e->bp = copy(bp); e->source = copy(source);
    return e;
}

static char *tool_path(const char *name)
{
    if (offline) return NULL;
    char *paths = copy(getenv("PATH") ? getenv("PATH") : "/usr/sbin:/usr/bin:/sbin:/bin");
    char *save = NULL, candidate[PATH_MAX];
    for (char *p = strtok_r(paths, ":", &save); p; p = strtok_r(NULL, ":", &save)) {
        if (snprintf(candidate, sizeof(candidate), "%s/%s", p, name) >= (int)sizeof(candidate)) continue;
        struct stat st;
        if (!stat(candidate, &st) && S_ISREG(st.st_mode) && !access(candidate, X_OK)) {
            free(paths);
            return copy(candidate);
        }
    }
    free(paths);
    return NULL;
}

static int64_t monotonic_ms(void)
{
    struct timespec t;
    if (clock_gettime(CLOCK_MONOTONIC, &t)) die("monotonic clock is unavailable");
    return (int64_t)t.tv_sec * 1000 + t.tv_nsec / 1000000;
}

static struct capture *capture(const char *name, const char *const *argv)
{
    report.captures = resize(report.captures, report.ncaptures + 1, sizeof(*report.captures));
    struct capture *c = &report.captures[report.ncaptures++];
    *c = (struct capture){copy(name), NULL, copy("unavailable"), NULL};
    if (offline) {
        char path[PATH_MAX];
        snprintf(path, sizeof(path), "/run/ub-smi/%s.txt", name);
        c->source = copy(path);
        c->output = read_file(path);
        if (!c->output) {
            snprintf(path, sizeof(path), "/run/ub-inspect/%s.txt", name);
            c->output = read_file(path);
            if (c->output) replace(&c->source, path);
        }
        if (c->output) replace(&c->status, "captured");
        return c;
    }
    c->source = copy(argv[0]);
    if (no_exec) { replace(&c->status, "disabled"); return c; }
    char *executable = tool_path(argv[0]);
    if (!executable) return c;
    int fd[2];
    if (pipe(fd)) { free(executable); replace(&c->status, "pipe-error"); return c; }
    pid_t pid = fork();
    if (pid == 0) {
        setpgid(0, 0);
        close(fd[0]);
        int input = open("/dev/null", O_RDONLY);
        if (input >= 0) { dup2(input, STDIN_FILENO); close(input); }
        dup2(fd[1], STDOUT_FILENO);
        dup2(fd[1], STDERR_FILENO);
        close(fd[1]);
        setenv("LC_ALL", "C", 1);
        execv(executable, (char *const *)argv);
        _exit(127);
    }
    free(executable);
    close(fd[1]);
    if (pid < 0) { close(fd[0]); replace(&c->status, "fork-error"); return c; }
    setpgid(pid, pid);
    fcntl(fd[0], F_SETFL, O_NONBLOCK);
    char *output = malloc(TEXT_LIMIT + 1);
    if (!output) die("out of memory");
    size_t used = 0;
    int status = 0;
    bool ended = false, eof = false, timed_out = false, limited = false;
    int64_t deadline = monotonic_ms() + timeout_ms;
    while (!ended || !eof) {
        ssize_t got = read(fd[0], output + used, TEXT_LIMIT - used);
        if (got > 0) used += (size_t)got;
        else if (got == 0) eof = true;
        else if (errno != EAGAIN && errno != EINTR) eof = true;
        if (!ended && waitpid(pid, &status, WNOHANG) == pid) ended = true;
        if (used == TEXT_LIMIT) { limited = true; break; }
        if (ended && eof) break;
        if (monotonic_ms() >= deadline) { timed_out = true; break; }
        struct pollfd pfd = {fd[0], POLLIN, 0};
        poll(&pfd, 1, 10);
    }
    if (timed_out || limited) {
        kill(-pid, SIGKILL);
        if (!ended) kill(pid, SIGKILL);
    }
    if (!ended) while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
    close(fd[0]);
    output[used] = 0;
    if (memchr(output, 0, used)) {
        replace(&c->status, "invalid-output");
    } else {
        c->output = copy(trim(output));
        if (timed_out) replace(&c->status, "timeout");
        else if (limited) replace(&c->status, "output-limit");
        else if (WIFEXITED(status) && WEXITSTATUS(status) == 0)
            replace(&c->status, "ok");
        else replace(&c->status, "command-error");
    }
    free(output);
    return c;
}

static bool usable(const struct capture *c)
{
    return c->output && (!strcmp(c->status, "ok") || !strcmp(c->status, "captured") ||
                         !strcmp(c->status, "command-error"));
}

static void parse_services(const struct capture *c)
{
    if (!c->output || !strstr(c->output, "LoadState=")) return;
    struct fields block = {0};
    char *text = copy(c->output), *line = text;
    for (;;) {
        char *end = strchr(line, '\n');
        if (end) *end = 0;
        if (!*line || !end) {
            char *equals = strchr(line, '=');
            if (equals) { *equals = 0; put(&block, line, equals + 1); }
            const char *id = value(&block, "Id"), *load = value(&block, "LoadState");
            if (id && load) {
                char status[256];
                snprintf(status, sizeof(status), "%s / %s / %s", load,
                         known(value(&block, "ActiveState")), known(value(&block, "SubState")));
                put(&report.services, id, status);
            }
            for (size_t i = 0; i < block.count; i++) {
                free(block.items[i].key); free(block.items[i].value);
            }
            free(block.items); block = (struct fields){0};
        } else {
            char *equals = strchr(line, '=');
            if (equals) { *equals = 0; put(&block, line, equals + 1); }
        }
        if (!end) break;
        line = end + 1;
    }
    free(text);
}

static size_t words(char *s, char **tokens, size_t capacity)
{
    size_t n = 0;
    char *save = NULL;
    for (char *p = strtok_r(s, " \t\r", &save); p; p = strtok_r(NULL, " \t\r", &save)) {
        if (n == capacity) return capacity + 1;
        tokens[n++] = p;
    }
    return n;
}

static int node_token(const char *s)
{
    const char *open = strrchr(s, '(');
    if (!open || open == s || !isdigit((unsigned char)open[1])) return -1;
    char *end;
    long slot = strtol(open + 1, &end, 10);
    if (slot < 1 || slot > 255 || strcmp(end, ")")) return -1;
    char id[16], name[256];
    if ((size_t)(open - s) >= sizeof(name)) return -1;
    snprintf(id, sizeof(id), "%ld", slot);
    snprintf(name, sizeof(name), "%.*s", (int)(open - s), s);
    int index = add_node(id);
    struct node *n = &report.nodes[index];
    replace(&n->slot, id);
    if (strcmp(name, "-")) replace(&n->name, name);
    return index;
}

static size_t parse_members(const struct capture *c, bool local)
{
    if (!usable(c)) return 0;
    char *text = copy(c->output), *save = NULL;
    size_t rows = 0;
    for (char *line = strtok_r(text, "\n", &save); line;
         line = strtok_r(NULL, "\n", &save)) {
        char *w[5];
        if (words(line, w, 5) != 4) continue;
        int index = node_token(w[0]);
        if (index < 0) continue;
        if (strstr(c->output, "ERROR:") || !strcmp(c->status, "command-error"))
            replace(&report.coverage, "partial");
        struct node *n = &report.nodes[index];
        if (strcmp(w[1], "-")) replace(&n->role, w[1]);
        if (strcmp(w[2], "-")) replace(&n->eid, w[2]);
        if (strcmp(w[3], "-")) replace(&n->guid, w[3]);
        else replace(&report.coverage, "partial");
        if (local) {
            if (rows) { free(text); die("display node returned multiple local identities"); }
            if (!node_option) {
                replace(&report.local_id, n->id);
                replace(&report.identity_source, c->source);
            }
        }
        rows++;
    }
    free(text);
    return rows;
}

static size_t parse_links(const struct capture *c)
{
    if (!usable(c)) return 0;
    char *text = copy(c->output), *save = NULL;
    size_t rows = 0;
    for (char *line = strtok_r(text, "\n", &save); line;
         line = strtok_r(NULL, "\n", &save)) {
        char *w[10];
        if (words(line, w, 10) != 9) continue;
        int a = node_token(w[1]), b = node_token(w[5]);
        if (a < 0 && b < 0) continue;
        if (strstr(c->output, "ERROR:") || !strcmp(c->status, "command-error"))
            replace(&report.coverage, "partial");
        struct edge *e = add_edge(a, b, w[3], w[7], strcmp(w[0], "-") ? 1 : 0,
                                  "ubsectl-static-cpu");
        e->id = copy(w[0]);
        e->asocket = copy(w[2]); e->bsocket = copy(w[6]);
        e->ainterface = copy(w[4]); e->binterface = copy(w[8]);
        if (a < 0 || b < 0 || !strcmp(w[3], "-") || !strcmp(w[7], "-"))
            replace(&report.coverage, "partial");
        rows++;
    }
    free(text);
    return rows;
}

static void free_fields(struct fields *f)
{
    for (size_t i = 0; i < f->count; i++) {
        free(f->items[i].key);
        free(f->items[i].value);
    }
    free(f->items);
    *f = (struct fields){0};
}

static int device_node(const char *id)
{
    if (!id) return -1;
    for (size_t i = 0; i < report.nnodes; i++) {
        const char *device = value(&report.nodes[i].config, "device_id");
        if (device && !strcmp(device, id)) return (int)i;
    }
    return -1;
}

static bool port_number(const char *s)
{
    if (!s || !isdigit((unsigned char)*s)) return false;
    char *end;
    errno = 0;
    unsigned long n = strtoul(s, &end, 10);
    return !errno && !*end && n <= 65535;
}

static void ini_section(int pass, const char *kind, const char *name, struct fields *fields)
{
    if (!strcmp(kind, "node") && pass == 0) {
        if (find_node(name) >= 0) die("duplicate node in topology file");
        const char *id = value(fields, "device_id");
        if (!id || device_node(id) >= 0) die("missing or duplicate node device_id in topology");
        int index = add_node(name);
        report.nodes[index].config = *fields;
        *fields = (struct fields){0};
        return;
    }
    if (!strcmp(kind, "link") && pass == 1) {
        const char *ap = value(fields, "a_port_idx"), *bp = value(fields, "b_port_idx");
        int a = device_node(value(fields, "a_device_id"));
        int b = device_node(value(fields, "b_device_id"));
        if (a < 0 || b < 0 || a == b || !port_number(ap) || !port_number(bp))
            die("topology link has an unknown endpoint or invalid port");
        for (size_t i = 0; i < report.nedges; i++) {
            struct edge *e = &report.edges[i];
            if ((e->a == a && !strcmp(e->ap, ap)) || (e->b == a && !strcmp(e->bp, ap)) ||
                (e->a == b && !strcmp(e->ap, bp)) || (e->b == b && !strcmp(e->bp, bp)))
                die("topology assigns a port to multiple links");
        }
        const char *up = value(fields, "link_up");
        int available = -1;
        if (up) {
            if (!strcmp(up, "true") || !strcmp(up, "1")) available = 1;
            else if (!strcmp(up, "false") || !strcmp(up, "0")) available = 0;
            else die("topology link_up must be true or false");
        }
        struct edge *e = add_edge(a, b, ap, bp, available, "simulator-config");
        e->id = copy(name);
    }
    free_fields(fields);
}

static void parse_ini(const char *path)
{
    char *input = read_path(path);
    if (!input) die("cannot read topology file");
    for (int pass = 0; pass < 2; pass++) {
        char *text = copy(input), *save = NULL;
        char kind[32] = "", name[256] = "";
        struct fields fields = {0};
        for (char *line = strtok_r(text, "\n", &save); line;
             line = strtok_r(NULL, "\n", &save)) {
            line = trim(line);
            if (!*line || *line == '#' || *line == ';') continue;
            if (*line == '[') {
                ini_section(pass, kind, name, &fields);
                char *quote = strchr(line, '"'), *last = strrchr(line, '"');
                if (!quote || last == quote || strcmp(trim(last + 1), "]"))
                    die("invalid topology section; expected [node or link \"name\"]");
                *quote = 0; *last = 0;
                const char *k = trim(line + 1), *n = quote + 1;
                if (!*n || strlen(k) >= sizeof(kind) || strlen(n) >= sizeof(name))
                    die("invalid topology section name");
                snprintf(kind, sizeof(kind), "%s", k);
                snprintf(name, sizeof(name), "%s", n);
                continue;
            }
            char *equals = strchr(line, '=');
            if (!equals || !*kind) die("invalid topology key/value line");
            *equals = 0;
            char *key = trim(line), *v = trim(equals + 1);
            if (!*key || !*v || value(&fields, key)) die("empty or duplicate topology property");
            put(&fields, key, v);
        }
        ini_section(pass, kind, name, &fields);
        free(text);
    }
    free(input);
    if (!report.nnodes) die("topology file contains no nodes");
    replace(&report.fabric_source, "simulator-config");
    replace(&report.coverage, "configured-only");
}

static bool guid_equal(const char *a, const char *b)
{
    if (!a || !b || !*a || !*b) return false;
    while (*a && !isalnum((unsigned char)*a)) a++;
    while (*b && !isalnum((unsigned char)*b)) b++;
    if (!*a || !*b) return false;
    while (*a || *b) {
        while (*a && !isalnum((unsigned char)*a)) a++;
        while (*b && !isalnum((unsigned char)*b)) b++;
        if (tolower((unsigned char)*a) != tolower((unsigned char)*b)) return false;
        if (!*a) return true;
        a++; b++;
    }
    return true;
}

static bool controller(const struct device *d)
{
    const char *index = value(&d->attrs, "entity_idx");
    const char *driver = value(&d->attrs, "bound_driver");
    if (index) return !strcmp(index, "0");
    return d->nports && (!driver || !strcmp(driver, "ubase"));
}

static void identify_local(void)
{
    if (report.local_id) {
        if (find_node(report.local_id) < 0) {
            if (topology_option || strcmp(known(report.fabric_source), "local-only"))
                die("local node identity is absent from the selected topology");
            add_node(report.local_id);
        }
        return;
    }
    int match = -1;
    for (size_t n = 0; n < report.nnodes; n++) {
        bool matched = false;
        for (size_t i = 0; i < report.nentities; i++)
            if (controller(&report.entities[i]) && guid_equal(report.nodes[n].guid,
                 value(&report.entities[i].attrs, "guid"))) matched = true;
        if (matched) {
            if (match >= 0) { match = -2; break; }
            match = (int)n;
        }
    }
    if (match >= 0) {
        replace(&report.local_id, report.nodes[match].id);
        replace(&report.identity_source, "sysfs-guid");
    } else {
        note("Local fabric identity is unknown; provide --node ID or make ubsectl display node available.");
    }
}

static int link_state(const char *s)
{
    if (s && !strcmp(s, "1")) return 1;
    if (s && !strcmp(s, "0")) return 0;
    return -1;
}

static void overlay_local(void)
{
    int local = report.local_id ? find_node(report.local_id) : -1;
    if (local < 0) return;
    for (size_t i = 0; i < report.nedges; i++) {
        struct edge *e = &report.edges[i];
        const char *port = e->a == local ? e->ap : e->b == local ? e->bp : NULL;
        if (!port) continue;
        int matches = 0, state = -1;
        for (size_t j = 0; j < report.nentities; j++) {
            struct device *d = &report.entities[j];
            if (!controller(d)) continue;
            for (size_t p = 0; p < d->nports; p++) {
                if (strcmp(d->ports[p].name + 4, port)) continue;
                /* Socket/port IDs reported by UBSE are hardware IDs, not
                 * necessarily the sysfs port indices. Match a peer GUID too. */
                int peer = e->a == local ? e->b : e->a;
                const char *neighbor = value(&d->ports[p].attrs, "neighbor_guid");
                bool sim = !strcmp(e->source, "simulator-config");
                if (!sim && (peer < 0 || !guid_equal(neighbor, report.nodes[peer].guid)))
                    continue;
                matches++;
                state = link_state(value(&d->ports[p].attrs, "linkup"));
            }
        }
        if (matches == 1) e->observed = state;
        else if (matches > 1)
            note("Multiple controllers use the same port index; per-edge live state is unknown until controller identity is resolved.");
    }
}

static bool memory_number(const char *text, uint64_t *number)
{
    if (!text || !isdigit((unsigned char)text[0])) return false;
    int base = !strncmp(text, "0x", 2) || !strncmp(text, "0X", 2) ? 16 : 10;
    char *end;
    errno = 0;
    uintmax_t parsed = strtoumax(text, &end, base);
    if (errno || *end || parsed > UINT64_MAX) return false;
    *number = (uint64_t)parsed;
    return true;
}

static void collect_windows(void)
{
    const uint64_t mib = UINT64_C(1) << 20;
    for (size_t i = 0; i < report.nentities; i++) {
        const struct device *entity = &report.entities[i];
        const char *raw = value(&entity->attrs, "mem_windows");
        if (!raw) continue;
        char *text = copy(raw), *save = NULL;
        for (char *line = strtok_r(text, "\n", &save); line;
             line = strtok_r(NULL, "\n", &save)) {
            char *fields[16];
            size_t n = words(line, fields, sizeof(fields) / sizeof(fields[0]));
            if (n == 0) continue;
            const char *cc = NULL, *nc = NULL;
            if (n <= sizeof(fields) / sizeof(fields[0]) && numbered(fields[0], "mar")) {
                for (size_t f = 1; f < n; f++) {
                    if (!strncmp(fields[f], "cc_size_mb=", 11)) cc = fields[f] + 11;
                    if (!strncmp(fields[f], "nc_size_mb=", 11)) nc = fields[f] + 11;
                }
            }
            uint64_t cacheable, noncacheable;
            if (!memory_number(cc, &cacheable) || !memory_number(nc, &noncacheable) ||
                cacheable > UINT64_MAX / mib || noncacheable > UINT64_MAX / mib) {
                note("A UB memory window record could not be decoded; see mem_windows in ub-smi -q.");
                continue;
            }
            report.windows = resize(report.windows, report.nwindows + 1, sizeof(*report.windows));
            report.windows[report.nwindows++] = (struct memory_window){
                entity, copy(fields[0]), cacheable * mib, noncacheable * mib,
            };
        }
        free(text);
    }
}

static void collect_regions(void)
{
    static const char base[] = "/sys/devices/obmm";
    char path[PATH_MAX];
    report.region_status = "unavailable";
    if (!path_for(path, sizeof(path), base)) return;
    DIR *dir = opendir(path);
    if (!dir) return;

    report.region_status = "observed";
    for (;;) {
        errno = 0;
        struct dirent *entry = readdir(dir);
        if (!entry) {
            if (errno) report.region_status = "partial";
            break;
        }
        if (!numbered(entry->d_name, "obmm_shmdev")) continue;
        struct fields attributes = {0};
        snprintf(path, sizeof(path), "%s/%s", base, entry->d_name);
        read_attr(&attributes, path, "type");
        read_attr(&attributes, path, "size");
        const char *type = known(value(&attributes, "type"));
        struct memory_regions *regions = NULL;
        if (!strcmp(type, "export")) regions = &report.exported;
        if (!strcmp(type, "import")) regions = &report.imported;
        uint64_t bytes;
        bool valid = regions && memory_number(value(&attributes, "size"), &bytes) &&
                     bytes > 0 && bytes <= UINT64_MAX - regions->bytes;
        free_fields(&attributes);
        if (!valid) {
            report.region_status = "partial";
            break;
        }
        regions->count++;
        regions->bytes += bytes;
    }
    closedir(dir);
}

static const char *const pool_keys[] = {
    "total", "used", "available_cleared", "available_uncleared", "max_total",
};

static void collect_ub_memory(void)
{
    static const char base[] = "/sys/kernel/obmm_mempool";
    size_t count = 0;
    char **names = children(base, &count);
    for (size_t i = 0; i < count; i++) {
        if (numbered(names[i], "obmm-")) {
            char path[PATH_MAX];
            if (snprintf(path, sizeof(path), "%s/%s", base, names[i]) >= (int)sizeof(path))
                die("memory pool path is too long");
            struct device *pool = add_device(&report.pools, &report.npools, names[i], path);
            for (size_t j = 0; j < sizeof(pool_keys) / sizeof(pool_keys[0]); j++)
                read_attr(&pool->attrs, path, pool_keys[j]);
        }
        free(names[i]);
    }
    free(names);
    read_attr(&report.obmm_parameters, "/sys/module/obmm/parameters", "mempool_size");
    read_attr(&report.obmm_parameters, "/sys/module/obmm/parameters", "mempool_allocator");
    collect_windows();
    collect_regions();
}

static int *topology_hops(int local, size_t count)
{
    if (!count) return NULL;
    int *hops = resize(NULL, count, sizeof(int));
    int *queue = resize(NULL, count, sizeof(int));
    for (size_t i = 0; i < count; i++) hops[i] = -1;
    size_t head = 0, tail = 0;
    if (local >= 0) { hops[local] = 0; queue[tail++] = local; }
    while (head < tail) {
        int n = queue[head++];
        for (size_t i = 0; i < report.nedges; i++) {
            const struct edge *e = &report.edges[i];
            if (e->available != 1) continue;
            int peer = e->a == n ? e->b : e->b == n ? e->a : -1;
            if (peer >= 0 && hops[peer] < 0) {
                hops[peer] = hops[n] + 1;
                queue[tail++] = peer;
            }
        }
    }
    free(queue);
    return hops;
}

static size_t utf8_length(const unsigned char *p)
{
    size_t n = *p >= 0xc2 && *p <= 0xdf ? 2 :
               *p >= 0xe0 && *p <= 0xef ? 3 : *p >= 0xf0 && *p <= 0xf4 ? 4 : 0;
    if (!n) return 0;
    uint32_t code = *p & (0x7fU >> n);
    for (size_t i = 1; i < n; i++) {
        if (!p[i] || (p[i] & 0xc0) != 0x80) return 0;
        code = (code << 6) | (p[i] & 0x3f);
    }
    if ((n == 3 && code < 0x800) || (n == 4 && code < 0x10000) ||
        (code >= 0xd800 && code <= 0xdfff) || code > 0x10ffff) return 0;
    return n;
}

static void json_string(const char *s)
{
    if (!s || !*s) { fputs("null", stdout); return; }
    putchar('"');
    for (const unsigned char *p = (const unsigned char *)s; *p; p++) {
        switch (*p) {
        case '"': fputs("\\\"", stdout); break;
        case '\\': fputs("\\\\", stdout); break;
        case '\n': fputs("\\n", stdout); break;
        case '\r': fputs("\\r", stdout); break;
        case '\t': fputs("\\t", stdout); break;
        default:
            if (*p < 32 || *p == 127) printf("\\u%04x", *p);
            else if (*p >= 128) {
                size_t n = utf8_length(p);
                if (n) { fwrite(p, 1, n, stdout); p += n - 1; }
                else printf("\\u%04x", *p);
            } else putchar(*p);
        }
    }
    putchar('"');
}

static void json_key(const char *key, const char *s)
{
    json_string(key); putchar(':'); json_string(s);
}

static void json_fields(const struct fields *f)
{
    putchar('{');
    for (size_t i = 0; i < f->count; i++) {
        if (i) putchar(',');
        json_key(f->items[i].key, f->items[i].value);
    }
    putchar('}');
}

static void json_devices(const struct device *devices, size_t count)
{
    putchar('[');
    for (size_t i = 0; i < count; i++) {
        const struct device *d = &devices[i];
        if (i) putchar(',');
        putchar('{'); json_key("name", d->name); putchar(',');
        json_key("source", d->source);
        fputs(",\"attributes\":", stdout); json_fields(&d->attrs);
        fputs(",\"ports\":", stdout); json_devices(d->ports, d->nports);
        putchar('}');
    }
    putchar(']');
}

static const char *state_name(int state)
{
    return state == 1 ? "up" : state == 0 ? "down" : "unknown";
}

static void json_regions(const struct memory_regions *regions)
{
    if (strcmp(report.region_status, "observed"))
        fputs("null", stdout);
    else
        printf("{\"count\":%zu,\"bytes\":%" PRIu64 "}", regions->count, regions->bytes);
}

static void json_ub_memory(void)
{
    fputs("{", stdout);
    json_key("obmm_device", value(&report.host, "obmm_device"));
    fputs(",\"obmm_parameters\":", stdout); json_fields(&report.obmm_parameters);
    fputs(",\"windows\":[", stdout);
    for (size_t i = 0; i < report.nwindows; i++) {
        const struct memory_window *window = &report.windows[i];
        if (i) putchar(',');
        putchar('{'); json_key("entity", window->entity->name); putchar(',');
        json_key("decoder", window->decoder);
        printf(",\"cacheable_bytes\":%" PRIu64 ",\"noncacheable_bytes\":%" PRIu64 "}",
               window->cacheable_bytes, window->noncacheable_bytes);
    }
    fputs("],\"pools\":", stdout); json_devices(report.pools, report.npools);
    fputs(",\"regions\":{", stdout); json_key("status", report.region_status);
    fputs(",\"exported\":", stdout); json_regions(&report.exported);
    fputs(",\"imported\":", stdout); json_regions(&report.imported);
    fputs("}}", stdout);
}

static void render_json(void)
{
    int local = report.local_id ? find_node(report.local_id) : -1;
    int *hops = topology_hops(local, report.nnodes);
    fputs("{\"schema_version\":1,", stdout);
    json_key("collected_at", report.timestamp);
    fputs(",\"collection_mode\":", stdout); json_string(offline ? "offline-capture" : "live");
    fputs(",\"host\":", stdout); json_fields(&report.host);
    fputs(",\"local_node\":{", stdout); json_key("id", report.local_id); putchar(',');
    json_key("identity_source", report.identity_source);
    fputs("},\"fabric\":{", stdout); json_key("source", report.fabric_source); putchar(',');
    json_key("coverage", report.coverage);
    fputs(",\"remote_health\":null,\"remote_capabilities\":null,\"nodes\":[", stdout);
    for (size_t i = 0; i < report.nnodes; i++) {
        const struct node *n = &report.nodes[i];
        if (i) putchar(',');
        putchar('{'); json_key("id", n->id); putchar(','); json_key("name", n->name);
        putchar(','); json_key("slot", n->slot); putchar(','); json_key("role", n->role);
        putchar(','); json_key("guid", n->guid); putchar(','); json_key("bonding_eid", n->eid);
        printf(",\"local\":%s,\"static_hops\":", (int)i == local ? "true" : "false");
        if (hops[i] >= 0) printf("%d", hops[i]); else fputs("null", stdout);
        fputs(",\"configuration\":", stdout); json_fields(&n->config); putchar('}');
    }
    fputs("],\"links\":[", stdout);
    for (size_t i = 0; i < report.nedges; i++) {
        const struct edge *e = &report.edges[i];
        if (i) putchar(',');
        putchar('{'); json_key("id", e->id); putchar(',');
        json_key("a", e->a >= 0 ? report.nodes[e->a].id : NULL); putchar(',');
        json_key("b", e->b >= 0 ? report.nodes[e->b].id : NULL); putchar(',');
        json_key("a_port", e->ap); putchar(','); json_key("b_port", e->bp); putchar(',');
        json_key("a_socket", e->asocket); putchar(','); json_key("b_socket", e->bsocket);
        putchar(','); json_key("a_interface", e->ainterface); putchar(',');
        json_key("b_interface", e->binterface); putchar(','); json_key("source", e->source);
        fputs(",\"reported_available\":", stdout);
        if (e->available < 0) fputs("null", stdout); else fputs(e->available ? "true" : "false", stdout);
        putchar(','); json_key("local_observed_state", state_name(e->observed)); putchar('}');
    }
    fputs("]},\"entities\":", stdout); json_devices(report.entities, report.nentities);
    fputs(",\"ub_memory\":", stdout); json_ub_memory();
    fputs(",\"urma\":", stdout); json_devices(report.urma, report.nurma);
    fputs(",\"network\":", stdout); json_devices(report.net, report.nnet);
    fputs(",\"tools\":", stdout); json_fields(&report.tools);
    fputs(",\"services\":", stdout); json_fields(&report.services);
    fputs(",\"collectors\":[", stdout);
    for (size_t i = 0; i < report.ncaptures; i++) {
        const struct capture *c = &report.captures[i];
        if (i) putchar(',');
        putchar('{'); json_key("name", c->name); putchar(','); json_key("status", c->status);
        putchar(','); json_key("source", c->source); putchar(','); json_key("output", c->output);
        putchar('}');
    }
    fputs("],\"notes\":[", stdout);
    for (size_t i = 0; i < report.nnotes; i++) {
        if (i) putchar(',');
        json_string(report.notes[i]);
    }
    puts("]}");
    free(hops);
}

/* Escape terminal control bytes in identifiers and firmware-provided strings. */
static void text_string(const char *s)
{
    for (const unsigned char *p = (const unsigned char *)known(s); *p; p++) {
        if (*p < 32 || *p == 127) printf("\\x%02x", *p);
        else putchar(*p);
    }
}

static void text_field(const char *label, const char *s)
{
    printf("  %-19s ", label); text_string(s); putchar('\n');
}

static void text_fields(const struct fields *f)
{
    for (size_t i = 0; i < f->count; i++) text_field(f->items[i].key, f->items[i].value);
}

struct column { const char *label; int width; };

static void text_cell(const char *s, int width, bool pad)
{
    const unsigned char *p = (const unsigned char *)known(s);
    while (*p) {
        wchar_t character;
        mbstate_t state = {0};
        size_t bytes = mbrtowc(&character, (const char *)p, MB_CUR_MAX, &state);
        bool escaped = bytes == (size_t)-1 || bytes == (size_t)-2;
        int cells = escaped ? -1 : wcwidth(character);
        if (cells < 0) {
            bytes = utf8_length(p);
            escaped = bytes == 0;
            if (escaped) bytes = 1;
            cells = escaped ? 4 : (int)bytes;
        }
        if (cells > width || (cells == width && p[bytes])) {
            putchar('~');
            width--;
            break;
        }
        if (escaped) printf("\\x%02x", *p);
        else fwrite(p, 1, bytes, stdout);
        p += bytes;
        width -= cells;
    }
    if (pad) while (width-- > 0) putchar(' ');
}

static void table_row(const struct column *columns, size_t count,
                      const char *const *values)
{
    for (size_t i = 0; i < count; i++) {
        fputs(i ? " | " : "  ", stdout);
        text_cell(values ? values[i] : columns[i].label, columns[i].width, i + 1 < count);
    }
    putchar('\n');
}

#define COLUMN_COUNT(columns) (sizeof(columns) / sizeof((columns)[0]))
#define TABLE_HEADER(columns) table_row(columns, COLUMN_COUNT(columns), NULL)
#define TABLE_ROW(columns, ...) \
    table_row(columns, COLUMN_COUNT(columns), (const char *const[]){__VA_ARGS__})

enum { SUMMARY_LIMIT = 12 };

static void more_rows(size_t shown, size_t total)
{
    if (shown != total) printf("  +%zu more (ub-smi -q)\n", total - shown);
}

static void render_fabric_summary(int local, const int *hops)
{
    printf("\nSuperPoD  |  %s / %s\n", known(report.fabric_source), known(report.coverage));
    if (!report.nnodes && !report.nedges) {
        puts("  Members unknown  |  Links unknown");
        return;
    }
    printf("  Members %zu  |  %s %zu  |  Remote health unknown\n",
           report.nnodes, !strcmp(report.fabric_source, "simulator-config")
               ? "Configured links" : "Reported links", report.nedges);
    if (!report.nnodes) return;

    static const struct column columns[] = {
        {"Node", 24}, {"Position", 8}, {"Slot", 10}, {"Role", 10}, {"Static hops", 11},
    };
    size_t shown = report.nnodes < SUMMARY_LIMIT ? report.nnodes : SUMMARY_LIMIT;
    TABLE_HEADER(columns);
    for (size_t i = 0; i < shown; i++) {
        /* Reserve a row for the local node when it falls beyond the summary. */
        size_t n = i;
        if (i + 1 == shown && local >= 0 && (size_t)local > i) n = (size_t)local;
        const struct node *node = &report.nodes[n];
        char label[512];
        if (strcmp(node->name, node->id))
            snprintf(label, sizeof(label), "%s [%s]", node->name, node->id);
        else
            snprintf(label, sizeof(label), "%s", node->id);
        char distance[24] = "unknown";
        if (hops[n] >= 0) snprintf(distance, sizeof(distance), "%d", hops[n]);
        TABLE_ROW(columns, label, (int)n == local ? "LOCAL" : "-",
                  node->slot, node->role, distance);
    }
    more_rows(shown, report.nnodes);
}

static void render_port_summary(void)
{
    size_t up = 0, down = 0, total = 0;
    for (size_t i = 0; i < report.nentities; i++) {
        const struct device *device = &report.entities[i];
        if (!controller(device)) continue;
        total += device->nports;
        for (size_t p = 0; p < device->nports; p++) {
            int state = link_state(value(&device->ports[p].attrs, "linkup"));
            if (state == 1) up++;
            if (state == 0) down++;
        }
    }
    puts("\nLocal UB ports");
    if (!total) {
        puts("  No controller ports detected. Check the UB driver.");
        return;
    }
    printf("  %zu UP  |  %zu DOWN  |  %zu unknown\n", up, down, total - up - down);
    static const struct column columns[] = {
        {"Entity", 16}, {"Port", 9}, {"State", 8}, {"Driver", 16}, {"Port CNA", 16},
    };
    size_t shown = 0;
    TABLE_HEADER(columns);
    for (size_t i = 0; i < report.nentities && shown < SUMMARY_LIMIT; i++) {
        const struct device *device = &report.entities[i];
        if (!controller(device)) continue;
        for (size_t p = 0; p < device->nports && shown < SUMMARY_LIMIT; p++, shown++) {
            const struct device *port = &device->ports[p];
            int state = link_state(value(&port->attrs, "linkup"));
            TABLE_ROW(columns, device->name, port->name,
                      state == 1 ? "UP" : state == 0 ? "DOWN" : "unknown",
                      value(&device->attrs, "bound_driver"), value(&port->attrs, "cna"));
        }
    }
    more_rows(shown, total);
}

static void display_bytes(char output[24], uint64_t bytes)
{
    static const char *const units[] = {"KiB", "MiB", "GiB", "TiB", "PiB", "EiB"};
    if (bytes < 1024) {
        snprintf(output, 24, "%" PRIu64 " B", bytes);
        return;
    }
    double size = (double)bytes / 1024.0;
    size_t unit = 0;
    while (size >= 1024.0 && unit + 1 < sizeof(units) / sizeof(units[0])) {
        size /= 1024.0;
        unit++;
    }
    snprintf(output, 24, "%.2f %s", size, units[unit]);
}

static void render_ub_memory(void)
{
    printf("\nUB Memory  |  OBMM %s\n", known(value(&report.host, "obmm_device")));
    if (report.nwindows) {
        static const struct column columns[] = {
            {"Entity", 16}, {"Decoder", 9}, {"Cacheable span", 14}, {"Non-cacheable span", 18},
        };
        size_t rows = details || report.nwindows < SUMMARY_LIMIT ? report.nwindows : SUMMARY_LIMIT;
        TABLE_HEADER(columns);
        for (size_t i = 0; i < rows; i++) {
            const struct memory_window *window = &report.windows[i];
            char cc[24], nc[24];
            display_bytes(cc, window->cacheable_bytes);
            display_bytes(nc, window->noncacheable_bytes);
            TABLE_ROW(columns, window->entity->name, window->decoder, cc, nc);
        }
        more_rows(rows, report.nwindows);
    } else {
        puts("  Address windows unknown");
    }

    if (report.npools) {
        puts("  OBMM pools by NUMA");
        static const struct column columns[] = {
            {"NUMA", 5}, {"Pool total", 10}, {"Used", 10},
            {"Cleared", 10}, {"Uncleared", 10}, {"Limit", 10},
        };
        size_t rows = details || report.npools < SUMMARY_LIMIT ? report.npools : SUMMARY_LIMIT;
        TABLE_HEADER(columns);
        for (size_t i = 0; i < rows; i++) {
            const struct device *pool = &report.pools[i];
            char sizes[sizeof(pool_keys) / sizeof(pool_keys[0])][24];
            for (size_t k = 0; k < sizeof(pool_keys) / sizeof(pool_keys[0]); k++) {
                uint64_t bytes;
                if (!memory_number(value(&pool->attrs, pool_keys[k]), &bytes))
                    snprintf(sizes[k], sizeof(sizes[k]), "unknown");
                else if (k == 4 && bytes == INT64_MAX)
                    snprintf(sizes[k], sizeof(sizes[k]), "uncapped");
                else
                    display_bytes(sizes[k], bytes);
            }
            TABLE_ROW(columns, pool->name + 5, sizes[0], sizes[1], sizes[2], sizes[3], sizes[4]);
        }
        more_rows(rows, report.npools);
    } else {
        puts("  OBMM pool statistics unavailable");
    }

    if (!strcmp(report.region_status, "observed")) {
        char exported[24], imported[24];
        display_bytes(exported, report.exported.bytes);
        display_bytes(imported, report.imported.bytes);
        printf("  Exported %s (%zu regions)  |  Imported %s (%zu regions)\n",
               exported, report.exported.count, imported, report.imported.count);
    } else {
        printf("  Exported / imported unknown (region listing %s)\n", report.region_status);
    }
    if (details) text_fields(&report.obmm_parameters);
}

static void render_urma_summary(void)
{
    puts("\nURMA  |  Reported link and device capabilities");
    if (!report.nurma) {
        puts("  No devices detected. Check /sys/class/ubcore and the URMA driver.");
        return;
    }
    static const struct column columns[] = {
        {"Device", 10}, {"Port", 6}, {"State", 7}, {"Speed", 9},
        {"MTU (B)", 7}, {"Max jetty", 9}, {"Max msg (B)", 11},
    };
    size_t total = 0, shown = 0;
    TABLE_HEADER(columns);
    for (size_t i = 0; i < report.nurma; i++) {
        const struct device *device = &report.urma[i];
        size_t rows = device->nports ? device->nports : 1;
        total += rows;
        for (size_t p = 0; p < rows && shown < SUMMARY_LIMIT; p++, shown++) {
            const struct device *port = device->nports ? &device->ports[p] : NULL;
            const struct fields *attrs = port ? &port->attrs : NULL;
            TABLE_ROW(columns, device->name, port ? port->name : "-",
                      attrs ? value(attrs, "state_label") : NULL,
                      attrs ? value(attrs, "active_speed_label") : NULL,
                      attrs ? value(attrs, "active_mtu_bytes") : NULL,
                      value(&device->attrs, "max_jetty"), value(&device->attrs, "max_msg_size"));
        }
    }
    more_rows(shown, total);
}

static void render_summary(int local)
{
    setlocale(LC_CTYPE, "");
    printf("UB-SMI  %s  [%s]\n", report.timestamp, offline ? "OFFLINE" : "LIVE");
    puts("-------------------------------------------------------------------------------");
    static const struct column columns[] = {
        {"Local node", 10}, {"OS", 25}, {"CPUs", 4}, {"RAM avail / total", 19},
    };
    char memory[128];
    snprintf(memory, sizeof(memory), "%s / %s", known(value(&report.host, "memory_available_display")),
             known(value(&report.host, "memory_total_display")));
    TABLE_HEADER(columns);
    TABLE_ROW(columns, report.local_id, value(&report.host, "os"),
              value(&report.host, "logical_cpus"), memory);
    int *hops = topology_hops(local, report.nnodes);
    render_fabric_summary(local, hops);
    free(hops);
    render_port_summary();
    render_ub_memory();
    render_urma_summary();
}

static void render_text(void)
{
    int local = report.local_id ? find_node(report.local_id) : -1;
    if (!details) {
        render_summary(local);
        if (report.nnotes) puts("\nObservations");
        size_t notes = report.nnotes < SUMMARY_LIMIT ? report.nnotes : SUMMARY_LIMIT;
        for (size_t i = 0; i < notes; i++) {
            printf("  - ");
            text_string(report.notes[i]);
            putchar('\n');
        }
        more_rows(notes, report.nnotes);
        puts("\nub-smi -q  Full topology and configuration   |   ub-smi --json  JSON");
        return;
    }
    printf("UB-SMI  %s  [%s, DETAILS]\n", report.timestamp,
           offline ? "offline capture" : "live collection");
    text_field("This node", report.local_id);
    text_field("Identity source", report.identity_source);
    text_field("Host", value(&report.host, "hostname"));
    text_field("OS", value(&report.host, "os"));
    text_field("Kernel", value(&report.host, "kernel"));
    printf("  CPUs / NUMA         %s logical / nodes %s\n",
           known(value(&report.host, "logical_cpus")), known(value(&report.host, "online")));
    text_field("CPU model", value(&report.host, "cpu_model"));
    text_field("Memory total", value(&report.host, "memory_total_display"));
    text_field("Memory available", value(&report.host, "memory_available_display"));
    printf("\nSuperPoD  |  source=%s  coverage=%s\n", known(report.fabric_source), known(report.coverage));
    printf("  Members: %zu  Static links: %zu  Remote health/capabilities: unknown\n",
           report.nnodes, report.nedges);
    size_t members = report.nnodes;
    int *hops = topology_hops(local, members);
    if (members) puts("  Position  Node [ID]  Slot  Role  Static hops from this node");
    for (size_t i = 0; i < members; i++) {
        const struct node *n = &report.nodes[i];
        printf("  %-8s  ", (int)i == local ? "* HERE" : ""); text_string(n->name);
        printf(" ["); text_string(n->id); printf("]  "); text_string(n->slot);
        printf("  "); text_string(n->role); printf("  ");
        if (hops[i] >= 0) printf("%d", hops[i]); else printf("unknown/no declared path");
        putchar('\n');
        text_field("GUID", n->guid);
        text_field("Bonding EID", n->eid);
        text_fields(&n->config);
    }
    if (report.nedges) puts("\nFabric links");
    for (size_t i = 0; i < report.nedges; i++) {
        const struct edge *e = &report.edges[i];
        printf("  "); text_string(e->a < 0 ? NULL : report.nodes[e->a].name);
        printf(":"); text_string(e->ap); printf(" <-> ");
        text_string(e->b < 0 ? NULL : report.nodes[e->b].name);
        printf(":"); text_string(e->bp);
        printf("  declared=%s  local-observed=%s\n", state_name(e->available), state_name(e->observed));
    }
    puts("  Static hops/wiring do not establish end-to-end liveness.");
    puts("\nLocal UB entities and ports (driver observations)");
    for (size_t i = 0; i < report.nentities; i++) {
        const struct device *d = &report.entities[i];
        printf("  "); text_string(d->name); printf("  driver=");
        text_string(value(&d->attrs, "bound_driver")); printf("  Primary CNA=");
        text_string(value(&d->attrs, "primary_cna")); printf("  ports=%zu\n", d->nports);
        text_fields(&d->attrs);
        for (size_t p = 0; p < d->nports; p++) {
            const struct device *port = &d->ports[p];
            printf("    "); text_string(port->name);
            printf(" %-7s -> GUID=", state_name(link_state(value(&port->attrs, "linkup"))));
            text_string(value(&port->attrs, "neighbor_guid")); printf(" port=");
            text_string(value(&port->attrs, "neighbor_port_idx")); putchar('\n');
        }
    }
    if (!report.nentities) puts("  No UB entities observed; check UB kernel support and driver initialization.");
    render_ub_memory();
    puts("\nLocal capabilities (reported limits, not measured throughput)");
    for (size_t i = 0; i < report.nurma; i++) {
        const struct device *d = &report.urma[i];
        printf("  URMA "); text_string(d->name); printf("  max_jetty=");
        text_string(value(&d->attrs, "max_jetty")); printf("  max_message=");
        text_string(value(&d->attrs, "max_msg_size")); putchar('\n');
        text_fields(&d->attrs);
        for (size_t p = 0; p < d->nports; p++) {
            printf("    "); text_string(d->ports[p].name); printf("  ");
            const struct fields *a = &d->ports[p].attrs;
            printf("state=%s speed=%s width=%s MTU_bytes=%s\n",
                   known(value(a, "state_label")), known(value(a, "active_speed_label")),
                   known(value(a, "active_width_label")), known(value(a, "active_mtu_bytes")));
        }
    }
    if (!report.nurma) puts("  URMA capabilities unknown; check /sys/class/ubcore and the device driver.");
    for (size_t i = 0; i < report.nnet; i++) {
        const struct device *d = &report.net[i];
        printf("  Net "); text_string(d->name); printf("  state=");
        text_string(value(&d->attrs, "operstate")); printf("  MTU=");
        text_string(value(&d->attrs, "mtu")); putchar('\n');
        if (value(&d->attrs, "ipv4")) text_field("IPv4", value(&d->attrs, "ipv4"));
        if (value(&d->attrs, "ipv6")) text_field("IPv6", value(&d->attrs, "ipv6"));
        text_fields(&d->attrs);
    }
    bool service_heading = false;
    for (size_t i = 0; i < report.services.count; i++) {
        const struct kv *s = &report.services.items[i];
        if (!service_heading) puts("\nLocal services (load / active / substate)");
        service_heading = true;
        text_field(s->key, s->value);
    }
    puts("\nHost details"); text_fields(&report.host);
    puts("\nCommunity tools"); text_fields(&report.tools);
    puts("\nCollectors");
    for (size_t i = 0; i < report.ncaptures; i++) {
        const struct capture *c = &report.captures[i];
        printf("  %s: %s\n", c->name, c->status);
        text_field("Output", c->output);
    }
    if (report.nnotes) puts("\nObservations / next steps");
    for (size_t i = 0; i < report.nnotes; i++) { printf("  - "); text_string(report.notes[i]); putchar('\n'); }
    free(hops);
}

static void free_devices(struct device *devices, size_t count)
{
    for (size_t i = 0; i < count; i++) {
        free(devices[i].name); free(devices[i].source);
        free_fields(&devices[i].attrs);
        free_devices(devices[i].ports, devices[i].nports);
    }
    free(devices);
}

static void cleanup(void)
{
    free_fields(&report.host); free_fields(&report.tools); free_fields(&report.services);
    free_fields(&report.obmm_parameters);
    free_devices(report.pools, report.npools);
    for (size_t i = 0; i < report.nwindows; i++) free(report.windows[i].decoder);
    free(report.windows);
    free_devices(report.entities, report.nentities);
    free_devices(report.urma, report.nurma); free_devices(report.net, report.nnet);
    for (size_t i = 0; i < report.nnodes; i++) {
        struct node *n = &report.nodes[i];
        free(n->id); free(n->name); free(n->slot); free(n->role); free(n->guid); free(n->eid);
        free_fields(&n->config);
    }
    free(report.nodes);
    for (size_t i = 0; i < report.nedges; i++) {
        struct edge *e = &report.edges[i];
        free(e->ap); free(e->bp); free(e->asocket); free(e->bsocket);
        free(e->ainterface); free(e->binterface); free(e->id); free(e->source);
    }
    free(report.edges);
    for (size_t i = 0; i < report.ncaptures; i++) {
        struct capture *c = &report.captures[i];
        free(c->name); free(c->output); free(c->status); free(c->source);
    }
    free(report.captures);
    for (size_t i = 0; i < report.nnotes; i++) free(report.notes[i]);
    free(report.notes);
    free(report.local_id); free(report.identity_source);
    free(report.fabric_source); free(report.coverage);
    free(root_owned);
}

static void read_sim_identity(const char *id_path)
{
    char *id = read_file(id_path);
    if (id && *id) {
        replace(&report.local_id, id);
        replace(&report.identity_source, id_path);
    }
    free(id);
    if (report.local_id) return;

    char *cmdline = read_file("/proc/cmdline"), *save = NULL;
    for (char *token = cmdline ? strtok_r(cmdline, " \t\n", &save) : NULL;
         token; token = strtok_r(NULL, " \t\n", &save)) {
        const char modern[] = "ub_smi_node=";
        const char legacy[] = "ub_inspect_node=";
        if (!strncmp(token, modern, sizeof(modern) - 1) && token[sizeof(modern) - 1]) {
            replace(&report.local_id, token + sizeof(modern) - 1);
            replace(&report.identity_source, "kernel-cmdline:ub_smi_node");
            break;
        }
        if (!strncmp(token, legacy, sizeof(legacy) - 1) && token[sizeof(legacy) - 1]) {
            replace(&report.local_id, token + sizeof(legacy) - 1);
            replace(&report.identity_source, "kernel-cmdline:ub_inspect_node");
        }
    }
    free(cmdline);
}

static void help(void)
{
    puts("Usage: ub-smi [-q|--details] [--json] [--no-exec]\n"
         "              [--topology FILE] [--node ID] [--root DIR]\n"
         "              [--timeout-ms N]\n\n"
         "Read-only local node and SuperPoD overview. No root required for sysfs.\n"
         "  -q, --details    Expand configuration, capabilities and collector output\n"
         "  --json           Emit schema_version=1 JSON with sources and coverage\n"
         "  --topology FILE  Simulator topology INI (configured wiring only)\n"
         "  --node ID        Authoritative local node ID in the selected topology\n"
         "  --root DIR       Offline proc/sys/etc/dev capture; never run host tools\n"
         "  --no-exec        Disable optional read-only community command queries\n"
         "  --timeout-ms N   Per-command deadline, 1..30000 ms (default: 2000)\n"
         "  -h, --help       Show this help\n\n"
         "Live hardware: reads UB/URMA sysfs and, if available, ubsectl display\n"
         "node, display cluster and display topo -t cpu. Static wiring and\n"
         "advertised capabilities do not establish payload readiness.\n"
         "Defaults: " SIM_CONFIG "/topology.ini and " SIM_CONFIG "/node-id.\n"
         "Offline command captures: ROOT/run/ub-smi/ubsectl-{node,cluster,topo}.txt");
}

int main(int argc, char **argv)
{
    signal(SIGPIPE, SIG_IGN);
    static const struct option options[] = {
        {"details", no_argument, NULL, 'q'}, {"json", no_argument, NULL, 'j'},
        {"topology", required_argument, NULL, 't'}, {"node", required_argument, NULL, 'n'},
        {"root", required_argument, NULL, 'r'}, {"no-exec", no_argument, NULL, 'x'},
        {"timeout-ms", required_argument, NULL, 'T'}, {"help", no_argument, NULL, 'h'},
        {NULL, 0, NULL, 0}
    };
    int option;
    while ((option = getopt_long(argc, argv, "qh", options, NULL)) != -1) {
        switch (option) {
        case 'q': details = true; break;
        case 'j': json = true; break;
        case 't': topology_option = optarg; break;
        case 'n': node_option = optarg; break;
        case 'r': {
            char resolved[PATH_MAX];
            struct stat st;
            if (!realpath(optarg, resolved) || stat(resolved, &st) || !S_ISDIR(st.st_mode))
                die("--root must name an existing capture directory");
            free(root_owned);
            root_owned = copy(resolved); root = root_owned; offline = true;
            break;
        }
        case 'x': no_exec = true; break;
        case 'T': {
            char *end;
            long n = strtol(optarg, &end, 10);
            if (!*optarg || *end || n < 1 || n > 30000) die("--timeout-ms must be 1..30000");
            timeout_ms = (int)n;
            break;
        }
        case 'h': help(); return 0;
        default: return 2;
        }
    }
    if (optind != argc) die("unexpected argument; use --help");
    if (node_option && (!*node_option || strlen(node_option) > 255)) die("invalid --node ID");
    replace(&report.fabric_source, "local-only"); replace(&report.coverage, "local-only");
    time_t now = time(NULL);
    struct tm utc;
    gmtime_r(&now, &utc);
    strftime(report.timestamp, sizeof(report.timestamp), "%Y-%m-%dT%H:%M:%SZ", &utc);
    collect_host(); collect_sysfs(); decode_urma_ports(); collect_live_addresses();
    collect_ub_memory();
    const char *tools[] = {"ubsectl", "lsub", "ubctl", "urma_admin", NULL};
    for (size_t i = 0; tools[i]; i++) {
        char *path = tool_path(tools[i]);
        put(&report.tools, tools[i], path ? path : offline ? "not-probed-offline" : "not-found");
        free(path);
    }
    char automatic[PATH_MAX];
    const char *topology = topology_option;
    const char *id_path = SIM_CONFIG "/node-id";
    if (!topology) {
        if (path_for(automatic, sizeof(automatic), SIM_CONFIG "/topology.ini") &&
            access(automatic, R_OK) == 0) {
            topology = automatic;
        } else if (path_for(automatic, sizeof(automatic), LEGACY_SIM_CONFIG "/topology.ini") &&
                   access(automatic, R_OK) == 0) {
            topology = automatic;
            id_path = LEGACY_SIM_CONFIG "/node-id";
        }
    }
    if (node_option) {
        replace(&report.local_id, node_option); replace(&report.identity_source, "--node");
    }
    if (topology) {
        parse_ini(topology);
        put(&report.host, "topology_file", topology);
        if (!node_option) read_sim_identity(id_path);
    } else {
        static const char *const node_cmd[] = {"ubsectl", "display", "node", NULL};
        static const char *const cluster_cmd[] = {"ubsectl", "display", "cluster", NULL};
        static const char *const topo_cmd[] = {"ubsectl", "display", "topo", "-t", "cpu", NULL};
        size_t self = parse_members(capture("ubsectl-node", node_cmd), true);
        size_t members = parse_members(capture("ubsectl-cluster", cluster_cmd), false);
        size_t links = parse_links(capture("ubsectl-topo", topo_cmd));
        if (self || members || links) {
            replace(&report.fabric_source, "ubsectl-static-cpu");
            if (!strcmp(report.coverage, "local-only")) replace(&report.coverage, "reported-cpu-scope");
            if (!members || !links) replace(&report.coverage, "partial");
        } else {
            note("SuperPoD membership/wiring is unknown; enable UBSE topology queries or supply --topology FILE --node ID for a simulator.");
        }
    }
    identify_local(); overlay_local();
    static const char *const service_cmd[] = {"systemctl", "show", "ubse.service",
        "ubs-engine.service", "linqu-w5-guest.service", "ub-w5.service",
        "--property=Id,LoadState,ActiveState,SubState", "--no-pager", NULL};
    parse_services(capture("services", service_cmd));
    if (details) {
        static const char *const lsub_cmd[] = {"lsub", "-t", NULL};
        static const char *const urma_cmd[] = {"urma_admin", "show", NULL};
        capture("lsub", lsub_cmd); capture("urma-admin", urma_cmd);
    }
    for (size_t i = 0; i < report.ncaptures; i++) {
        const struct capture *c = &report.captures[i];
        if (!strcmp(c->status, "timeout") || !strcmp(c->status, "command-error") ||
            !strcmp(c->status, "output-limit")) {
            char message[256];
            snprintf(message, sizeof(message), "%s: %s; check command permissions, service state, or --timeout-ms.",
                     c->name, c->status);
            note(message);
        }
    }
    if (json) render_json(); else render_text();
    cleanup();
    return ferror(stdout) ? 1 : 0;
}
