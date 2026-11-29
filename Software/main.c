// Tiny monitor shell over the UART. Type "help".
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "platform.h"

// ---------------------------------------------------------------- workload
enum { WORK_SLOTS = 8, WORK_ROUNDS = 64 };

static volatile int32_t initial_values[WORK_SLOTS] = {
    -37, 19, 103, -211, 7, 83, -9, 41
};
static volatile uint32_t initial_checksum = UINT32_C(0x13579bdf);
static volatile int32_t work_values[WORK_SLOTS];
static volatile unsigned completed_runs;

static void run_workload(void)
{
    uint32_t checksum = initial_checksum;
    for (unsigned slot = 0; slot < WORK_SLOTS; ++slot)
        work_values[slot] = initial_values[slot];

    for (unsigned round = 0; round < WORK_ROUNDS; ++round) {
        unsigned slot = round & (WORK_SLOTS - 1);
        unsigned neighbor = (slot + 3) & (WORK_SLOTS - 1);
        int32_t divisor = 3 + (int32_t)(round & 15);
        int32_t mixed = work_values[slot] * 13 - work_values[neighbor] + (int32_t)round;
        int32_t quotient = mixed / divisor;
        int32_t remainder = mixed % divisor;
        work_values[slot] = quotient - 5 * remainder;

        if (remainder < 0)
            checksum ^= (uint32_t)quotient << slot;
        else
            checksum += ((uint32_t)quotient << 3) ^ (uint32_t)remainder;
        checksum = (checksum << 5) | (checksum >> 27);
    }

    int32_t sum = 0;
    for (unsigned slot = 0; slot < WORK_SLOTS; ++slot)
        sum += work_values[slot];

    unsigned run = ++completed_runs;
    int passed = checksum == UINT32_C(0xbbbd5367) && sum == 4239;
    printf("run %u: checksum=%08lx sum=%ld %s\n", run,
           (unsigned long)checksum, (long)sum, passed ? "PASS" : "FAIL");
    if (!passed)
        puts("Expected checksum=bbbd5367 sum=4239");
}

// ---------------------------------------------------------------- input
static int read_line(char *line, size_t capacity)
{
    size_t length = 0;
    int overflow = 0;
    int character;
    while ((character = getchar()) != EOF) {
        if (character == '\r' || character == '\n') {
            putchar('\n');
            line[length] = '\0';
            return overflow ? -1 : 1;
        }
        if (character == '\b' || character == 127) {
            if (!overflow && length != 0) {
                --length;
                fputs("\b \b", stdout);
            }
        } else if (character >= ' ' && character <= '~') {
            if (length + 1 < capacity) {
                line[length++] = (char)character;
                putchar(character);
            } else {
                overflow = 1;
            }
        }
        fflush(stdout);
    }
    return 0;
}

// Splits line into whitespace-separated words; returns the count.
enum { MAX_ARGS = 8 };
static int split(char *line, char **argv)
{
    int argc = 0;
    for (char *word = strtok(line, " "); word && argc < MAX_ARGS; word = strtok(NULL, " "))
        argv[argc++] = word;
    return argc;
}

// Number in decimal, 0x hex or leading-minus form. Returns 0 on junk.
static int number(const char *text, uint32_t *value)
{
    char *end;
    *value = (uint32_t)strtoul(text, &end, 0);
    if (*text == '-')
        *value = (uint32_t)strtol(text, &end, 0);
    return end != text && *end == '\0';
}

static uint64_t cycles(void)
{
    uint32_t high, low;
    do {
        high = read_csr(mcycleh);
        low = read_csr(mcycle);
    } while (high != read_csr(mcycleh));
    return ((uint64_t)high << 32) | low;
}

// ---------------------------------------------------------------- commands
typedef void (*command_fn)(int argc, char **argv);
struct command {
    const char *name, *usage, *help;
    int min_args, max_args; // excluding the command name
    command_fn run;
};
static const struct command commands[];

static void cmd_help(int argc, char **argv)
{
    (void)argc; (void)argv;
    for (const struct command *c = commands; c->name; ++c)
        printf("  %-6s %-18s %s\n", c->name, c->usage, c->help);
    puts("  Numbers take decimal or 0x hex.");
}

static void cmd_echo(int argc, char **argv)
{
    for (int i = 1; i < argc; ++i)
        printf(i + 1 < argc ? "%s " : "%s", argv[i]);
    putchar('\n');
}

static void cmd_peek(int argc, char **argv)
{
    uint32_t address, count = 1;
    if (!number(argv[1], &address) || (argc > 2 && !number(argv[2], &count))) {
        puts("bad number");
        return;
    }
    address &= ~3u;
    if (count > 256) count = 256;
    for (uint32_t i = 0; i < count; ++i) {
        if (i % 4 == 0)
            printf(i ? "\n%08lx:" : "%08lx:", (unsigned long)(address + 4 * i));
        printf(" %08lx", (unsigned long)REG32(address + 4 * i));
    }
    putchar('\n');
}

static void cmd_poke(int argc, char **argv)
{
    (void)argc;
    uint32_t address, value;
    if (!number(argv[1], &address) || !number(argv[2], &value)) {
        puts("bad number");
        return;
    }
    REG32(address & ~3u) = value;
}

static void cmd_calc(int argc, char **argv)
{
    (void)argc;
    uint32_t a, b, r;
    char op = argv[2][0];
    if (!number(argv[1], &a) || !number(argv[3], &b) || argv[2][1] != '\0') {
        puts("usage: calc <a> <op> <b>");
        return;
    }
    switch (op) {
    case '+': r = a + b; break;
    case '-': r = a - b; break;
    case '*': r = a * b; break;
    case '/': if (!b) { puts("divide by zero"); return; } r = (uint32_t)((int32_t)a / (int32_t)b); break;
    case '%': if (!b) { puts("divide by zero"); return; } r = (uint32_t)((int32_t)a % (int32_t)b); break;
    case '&': r = a & b; break;
    case '|': r = a | b; break;
    case '^': r = a ^ b; break;
    case '<': r = a << (b & 31); break;
    case '>': r = a >> (b & 31); break;
    default: puts("ops: + - * / % & | ^ < >"); return;
    }
    printf("%ld (0x%08lx)\n", (long)(int32_t)r, (unsigned long)r);
}

static void cmd_fib(int argc, char **argv)
{
    (void)argc;
    uint32_t n;
    if (!number(argv[1], &n) || n > 47) { puts("usage: fib <0-47>"); return; }
    uint32_t previous = 0, current = 1;
    for (uint32_t i = 0; i < n; ++i) {
        uint32_t next = previous + current;
        previous = current;
        current = next;
    }
    printf("fib(%lu) = %lu\n", (unsigned long)n, (unsigned long)previous);
}

static void cmd_fact(int argc, char **argv)
{
    (void)argc;
    uint32_t n;
    if (!number(argv[1], &n) || n > 12) { puts("usage: fact <0-12>"); return; }
    uint32_t result = 1;
    for (uint32_t i = 2; i <= n; ++i)
        result *= i;
    printf("fact(%lu) = %lu\n", (unsigned long)n, (unsigned long)result);
}

static void cmd_primes(int argc, char **argv)
{
    (void)argc;
    uint32_t limit;
    if (!number(argv[1], &limit) || limit < 2 || limit > 10000) {
        puts("usage: primes <2-10000>");
        return;
    }
    unsigned found = 0;
    for (uint32_t n = 2; n <= limit; ++n) {
        int prime = 1;
        for (uint32_t d = 2; d * d <= n; ++d)
            if (n % d == 0) { prime = 0; break; }
        if (prime)
            printf(++found % 10 ? "%lu " : "%lu\n", (unsigned long)n);
    }
    printf("\n%u primes\n", found);
}

static void cmd_run(int argc, char **argv)
{
    uint32_t times = 1;
    if (argc > 1 && (!number(argv[1], &times) || times == 0)) {
        puts("usage: run [count]");
        return;
    }
    uint64_t start = cycles();
    for (uint32_t i = 0; i < times; ++i)
        run_workload();
    printf("%lu cycles\n", (unsigned long)(cycles() - start));
}

static void cmd_time(int argc, char **argv)
{
    (void)argc; (void)argv;
    uint64_t c = cycles();
    // newlib-nano printf has no %llu: print the 64-bit count in hex.
    printf("uptime %lu s, mcycle 0x%08lx%08lx\n",
           (unsigned long)seconds, (unsigned long)(c >> 32), (unsigned long)c);
}

static void cmd_csr(int argc, char **argv)
{
    (void)argc; (void)argv;
    printf("misa     %08lx\n", (unsigned long)read_csr(misa));
    printf("mstatus  %08lx\n", (unsigned long)read_csr(mstatus));
    printf("mie      %08lx\n", (unsigned long)read_csr(mie));
    printf("mip      %08lx\n", (unsigned long)read_csr(mip));
    printf("mtvec    %08lx\n", (unsigned long)read_csr(mtvec));
    printf("mepc     %08lx\n", (unsigned long)read_csr(mepc));
    printf("mcause   %08lx\n", (unsigned long)read_csr(mcause));
    printf("mscratch %08lx\n", (unsigned long)read_csr(mscratch));
}

static void cmd_baud(int argc, char **argv)
{
    uint32_t divider;
    if (argc == 1) {
        printf("BAUD_DIV = %lu cycles/bit\n", (unsigned long)UART_BAUD_DIV);
        return;
    }
    if (!number(argv[1], &divider) || divider < 2) { puts("usage: baud [>=2]"); return; }
    fflush(stdout);
    while (UART_TX_BUSY & 1u) {
    }
    UART_BAUD_DIV = divider;
}

// ---------------------------------------------------------------- pong
// Drawn with ANSI cursor moves, updating only changed cells: the UART is the
// bottleneck, so the game writes raw bytes and runs the link at BAUD_DIV 4.
enum { PONG_W = 40, PONG_H = 16, PADDLE = 4, PONG_WIN = 5 };

static void tx(char c)
{
    while (UART_TX_BUSY & 1u) {
    }
    UART_TX_DATA = (uint8_t)c;
}
static void tx_text(const char *s) { while (*s) tx(*s++); }
static void tx_number(unsigned n)
{
    char digits[10];
    int i = 0;
    do { digits[i++] = (char)('0' + n % 10); n /= 10; } while (n);
    while (i) tx(digits[--i]);
}
// Field cell (x, y) -> screen; the border occupies row 1 and column 1.
static void at(int x, int y)
{
    tx('\x1b'); tx('[');
    tx_number((unsigned)(y + 2)); tx(';');
    tx_number((unsigned)(x + 2)); tx('H');
}
static void cell(int x, int y, char c) { at(x, y); tx(c); }

static void draw_paddle(int x, int top, char c)
{
    for (int i = 0; i < PADDLE; ++i)
        cell(x, top + i, c);
}

// Moves a paddle one row, redrawing only its two changed ends.
static void move_paddle(int x, int *top, int step)
{
    int next = *top + step;
    if (next < 0 || next > PONG_H - PADDLE)
        return;
    if (step > 0) { cell(x, *top, ' '); cell(x, next + PADDLE - 1, '|'); }
    else          { cell(x, *top + PADDLE - 1, ' '); cell(x, next, '|'); }
    *top = next;
}

static void draw_score(unsigned you, unsigned cpu)
{
    at(0, PONG_H + 1);
    tx_text("you "); tx_number(you); tx_text("  cpu "); tx_number(cpu);
    tx_text("   w/s move, q quits ");
}

static void cmd_pong(int argc, char **argv)
{
    (void)argc; (void)argv;
    const int left = 1, right = PONG_W - 2;
    int you_top = (PONG_H - PADDLE) / 2, cpu_top = you_top;
    int bx = PONG_W / 2, by = PONG_H / 2, vx = 1, vy = 1;
    unsigned you = 0, cpu = 0, frame = 0;

    fflush(stdout);
    while (UART_TX_BUSY & 1u) {
    }
    uint32_t saved_baud = UART_BAUD_DIV;
    UART_BAUD_DIV = 4; // 2 works, 4 leaves sampling margin

    // Screen: clear, hide cursor, border.
    tx_text("\x1b[2J\x1b[?25l\x1b[H");
    for (int x = 0; x < PONG_W + 2; ++x) tx('-');
    for (int y = 0; y < PONG_H; ++y) { at(-1, y); tx('|'); at(PONG_W, y); tx('|'); }
    at(-1, PONG_H);
    for (int x = 0; x < PONG_W + 2; ++x) tx('-');
    draw_paddle(left, you_top, '|');
    draw_paddle(right, cpu_top, '|');
    draw_score(you, cpu);

    const uint64_t frame_cycles = CPU_HZ / 15;
    uint64_t next_frame = cycles() + frame_cycles;
    int quit = 0;
    while (!quit && you < PONG_WIN && cpu < PONG_WIN) {
        // Input: drain every waiting key straight from the UART.
        while (UART_RX_READY & 1u) {
            char key = (char)UART_RX_DATA;
            if (key == 'q') quit = 1;
            else if (key == 'w') move_paddle(left, &you_top, -1);
            else if (key == 's') move_paddle(left, &you_top, 1);
        }
        if (cycles() < next_frame)
            continue;
        next_frame += frame_cycles;
        ++frame;

        // CPU paddle tracks the ball on two frames out of three (beatable).
        if (frame % 3) {
            int center = cpu_top + PADDLE / 2;
            if (by < center) move_paddle(right, &cpu_top, -1);
            else if (by > center) move_paddle(right, &cpu_top, 1);
        }

        // Ball: bounce off the walls, then the paddles; past a paddle scores.
        int nx = bx + vx, ny = by + vy;
        if (ny < 0 || ny >= PONG_H) { vy = -vy; ny = by + vy; }
        if (nx == left && vx < 0 && ny >= you_top && ny < you_top + PADDLE) { vx = 1; nx = bx + vx; }
        if (nx == right && vx > 0 && ny >= cpu_top && ny < cpu_top + PADDLE) { vx = -1; nx = bx + vx; }
        cell(bx, by, ' ');
        if (nx < 0 || nx >= PONG_W) {
            if (nx < 0) ++cpu; else ++you;
            draw_score(you, cpu);
            draw_paddle(left, you_top, '|');   // repair cells the ball crossed
            draw_paddle(right, cpu_top, '|');
            bx = PONG_W / 2; by = PONG_H / 2;
            vx = nx < 0 ? 1 : -1;
            vy = (read_csr(mcycle) & 1) ? 1 : -1;
            next_frame = cycles() + 10 * frame_cycles; // pause after a point
            cell(bx, by, 'O');
            continue;
        }
        bx = nx; by = ny;
        cell(bx, by, 'O');
    }

    at(0, PONG_H + 2);
    if (!quit)
        tx_text(you > cpu ? "You win!" : "CPU wins.");
    tx_text("\x1b[?25h\r\n"); // show cursor
    while (UART_TX_BUSY & 1u) {
    }
    UART_BAUD_DIV = saved_baud;
}

static void cmd_clear(int argc, char **argv)
{
    (void)argc; (void)argv;
    fputs("\x1b[2J\x1b[H", stdout);
}

static const struct command commands[] = {
    {"help",   "",                   "list commands",                  0, 0, cmd_help},
    {"echo",   "<text...>",          "print text",                     0, MAX_ARGS, cmd_echo},
    {"peek",   "<addr> [words]",     "dump memory or device words",    1, 2, cmd_peek},
    {"poke",   "<addr> <value>",     "write one word",                 2, 2, cmd_poke},
    {"calc",   "<a> <op> <b>",       "integer arithmetic",             3, 3, cmd_calc},
    {"fib",    "<0-47>",             "Fibonacci number",               1, 1, cmd_fib},
    {"fact",   "<0-12>",             "factorial",                      1, 1, cmd_fact},
    {"primes", "<limit>",            "primes up to limit",             1, 1, cmd_primes},
    {"run",    "[count]",            "self-checking workload, timed",  0, 1, cmd_run},
    {"time",   "",                   "uptime and cycle count",         0, 0, cmd_time},
    {"csr",    "",                   "machine CSRs",                   0, 0, cmd_csr},
    {"baud",   "[div]",              "show or set UART divider",       0, 1, cmd_baud},
    {"clear",  "",                   "clear the screen",               0, 0, cmd_clear},
    {"pong",   "",                   "play pong (w/s, q quits)",       0, 0, cmd_pong},
    {NULL, NULL, NULL, 0, 0, NULL},
};

static void run_command(char *line)
{
    char *argv[MAX_ARGS];
    int argc = split(line, argv);
    if (argc == 0)
        return;
    for (const struct command *c = commands; c->name; ++c) {
        if (strcmp(argv[0], c->name) != 0)
            continue;
        if (argc - 1 < c->min_args || argc - 1 > c->max_args)
            printf("usage: %s %s\n", c->name, c->usage);
        else
            c->run(argc, argv);
        return;
    }
    printf("%s: unknown command (try help)\n", argv[0]);
}

int main(void)
{
    char line[80];
    set_interval(CPU_HZ); // one tick per second
    puts("Anvil-Core monitor. Type help.");
    for (;;) {
        fputs("anvil> ", stdout);
        fflush(stdout);
        int status = read_line(line, sizeof line);
        if (status == 0)
            break;
        if (status < 0)
            puts("line too long");
        else
            run_command(line);
    }
    return 0;
}
