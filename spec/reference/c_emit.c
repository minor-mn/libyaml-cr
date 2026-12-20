#include <yaml.h>

#include <stdlib.h>
#include <stdio.h>
#include <assert.h>
#include "../libyaml/src/src/yaml_private.h"

int get_line(FILE * input, char *line);
char *get_anchor(char sigil, char *line, char *anchor);
char *get_tag(char *line, char *tag);
int get_value(char *line, char *value, int *style);
int usage(int ret);
int style_adj(int style, char *line);

int main(int argc, char *argv[])
{
    FILE *input;
    yaml_emitter_t emitter;
    yaml_event_t event;
    yaml_version_directive_t *version_directive = NULL;

    int canonical = 0;
    int unicode = 0;
    static char line[65536];
    yaml_tag_directive_t tds[16]; int ntd = 0; yaml_version_directive_t pvd; int have_pvd = 0;
    int str_enc = YAML_UTF8_ENCODING;
    int foundfile = 0;
    int i = 0;
    int minor = 0;
    int flow = -1; /** default no flow style collections */
    int opt_indent = -100, opt_width = -100, opt_break = 0, opt_encoding = 0;

    for (i = 1; i < argc; i++) {
        if (strncmp(argv[i], "--help", 6) == 0)
            return usage(0);
        if (strncmp(argv[i], "-h", 2) == 0)
            return usage(0);
        if (strncmp(argv[i], "--flow", 6) == 0) {
            if (i+1 == argc)
                return usage(1);
            i++;
            if (strncmp(argv[i], "keep", 4) == 0)
                flow = 0;
            else if (strncmp(argv[i], "on", 2) == 0)
                flow = 1;
            else if (strncmp(argv[i], "off", 3) == 0)
                flow = -1;
            else
                return usage(1);
        }
        else if (strncmp(argv[i], "--directive", 11) == 0) {
            if (i+1 == argc)
                return usage(1);
            i++;
            if (strncmp(argv[i], "1.1", 3) == 0)
                minor = 1;
            else if (strncmp(argv[i], "1.2", 3) == 0)
                minor = 2;
            else
                return usage(1);
        }
        else if (strcmp(argv[i], "--canonical") == 0) canonical = 1;
        else if (strcmp(argv[i], "--unicode") == 0) unicode = 1;
        else if (strcmp(argv[i], "--indent") == 0) opt_indent = atoi(argv[++i]);
        else if (strcmp(argv[i], "--width") == 0) opt_width = atoi(argv[++i]);
        else if (strcmp(argv[i], "--break") == 0) {
            i++;
            if (strcmp(argv[i], "cr") == 0) opt_break = YAML_CR_BREAK;
            else if (strcmp(argv[i], "ln") == 0) opt_break = YAML_LN_BREAK;
            else if (strcmp(argv[i], "crln") == 0) opt_break = YAML_CRLN_BREAK;
            else return usage(1);
        }
        else if (strcmp(argv[i], "--encoding") == 0) {
            i++;
            if (strcmp(argv[i], "utf8") == 0) opt_encoding = YAML_UTF8_ENCODING;
            else if (strcmp(argv[i], "utf16le") == 0) opt_encoding = YAML_UTF16LE_ENCODING;
            else if (strcmp(argv[i], "utf16be") == 0) opt_encoding = YAML_UTF16BE_ENCODING;
            else return usage(1);
        }
        else if (!foundfile) {
            input = fopen(argv[i], "rb");
            foundfile = 1;
        }

    }
    if (minor) {
        version_directive = YAML_MALLOC_STATIC(yaml_version_directive_t);
        version_directive->major = 1;
        version_directive->minor = minor;
    }
    if (!foundfile)
        input = stdin;

    assert(input);

    if (!yaml_emitter_initialize(&emitter)) {
        fprintf(stderr, "Could not initalize the emitter object\n");
        return 1;
    }
    yaml_emitter_set_output_file(&emitter, stdout);
    yaml_emitter_set_canonical(&emitter, canonical);
    yaml_emitter_set_unicode(&emitter, unicode);
    if (opt_indent != -100) yaml_emitter_set_indent(&emitter, opt_indent);
    if (opt_width != -100) yaml_emitter_set_width(&emitter, opt_width);
    if (opt_break) yaml_emitter_set_break(&emitter, opt_break);
    if (opt_encoding) yaml_emitter_set_encoding(&emitter, opt_encoding);


    while (get_line(input, line)) {
        int ok;
        char anchor[256];
        char tag[256];
        int implicit;
        int style;

        if (strncmp(line, "%TAG ", 5) == 0) {
            char *h = strdup(line + 5); char *p = strchr(h, ' ');
            if (p) { *p = 0; p++; } else p = h + strlen(h);
            tds[ntd].handle = (yaml_char_t *)h; tds[ntd].prefix = (yaml_char_t *)p; ntd++;
            continue;
        }
        else if (strncmp(line, "%YAML ", 6) == 0) {
            sscanf(line + 6, "%d %d", &pvd.major, &pvd.minor); have_pvd = 1;
            continue;
        }
        else if (strncmp(line, "+STX", 4) == 0) {
            int e = strstr(line, "utf16le") ? YAML_UTF16LE_ENCODING : strstr(line, "utf16be") ? YAML_UTF16BE_ENCODING : strstr(line, "utf8") ? YAML_UTF8_ENCODING : YAML_ANY_ENCODING;
            ok = yaml_stream_start_event_initialize(&event, e);
        }
        else if (strncmp(line, "+DOC", 4) == 0 && (ntd || have_pvd)) {
            implicit = strncmp(line+4, " ---", 4) != 0;
            ok = yaml_document_start_event_initialize(&event, have_pvd ? &pvd : version_directive, tds, tds + ntd, implicit);
            ntd = 0; have_pvd = 0;
        }
        else if (strncmp(line, "=VAX", 4) == 0) {
            int style; int length; int pi = line[5] == '1'; int qi = line[7] == '1';
            static char value[65536];
            length = get_value(line + 4, value, &style);
            if (line[9] == '1') style = YAML_ANY_SCALAR_STYLE;
            ok = yaml_scalar_event_initialize(&event, (yaml_char_t *)
                                              get_anchor('&', line, anchor), (yaml_char_t *) get_tag(line, tag), (yaml_char_t *) value, length, pi, qi, style);
        }
        else if (strncmp(line, "+MAI", 4) == 0 || strncmp(line, "+SEI", 4) == 0) {
            int fl = strstr(line, "{}") || strstr(line, "[]");
            if (line[1] == 'M')
                ok = yaml_mapping_start_event_initialize(&event, (yaml_char_t *) get_anchor('&', line, anchor), (yaml_char_t *) get_tag(line, tag), 1, fl ? YAML_FLOW_MAPPING_STYLE : YAML_BLOCK_MAPPING_STYLE);
            else
                ok = yaml_sequence_start_event_initialize(&event, (yaml_char_t *) get_anchor('&', line, anchor), (yaml_char_t *) get_tag(line, tag), 1, fl ? YAML_FLOW_SEQUENCE_STYLE : YAML_BLOCK_SEQUENCE_STYLE);
        }
        else if (strncmp(line, "+STR", 4) == 0) {
            ok = yaml_stream_start_event_initialize(&event, YAML_UTF8_ENCODING);
        }
        else if (strncmp(line, "-STR", 4) == 0) {
            ok = yaml_stream_end_event_initialize(&event);
        }
        else if (strncmp(line, "+DOC", 4) == 0) {
            implicit = strncmp(line+4, " ---", 4) != 0;
            ok = yaml_document_start_event_initialize(&event, version_directive, NULL, NULL, implicit);
        }
        else if (strncmp(line, "-DOC", 4) == 0) {
            implicit = strncmp(line+4, " ...", 4) != 0;
            ok = yaml_document_end_event_initialize(&event, implicit);
        }
        else if (strncmp(line, "+MAP", 4) == 0) {
            style = YAML_BLOCK_MAPPING_STYLE;
            if (flow == 1)
                style = YAML_FLOW_MAPPING_STYLE;
            else if (flow == 0 && strncmp(line+5, "{}", 2) == 0)
                style = YAML_FLOW_MAPPING_STYLE;
            ok = yaml_mapping_start_event_initialize(&event, (yaml_char_t *)
                                                     get_anchor('&', line, anchor), (yaml_char_t *)
                                                     get_tag(line, tag), 0, style);
        }
        else if (strncmp(line, "-MAP", 4) == 0) {
            ok = yaml_mapping_end_event_initialize(&event);
        }
        else if (strncmp(line, "+SEQ", 4) == 0) {
            style = YAML_BLOCK_SEQUENCE_STYLE;
            if (flow == 1)
                style = YAML_FLOW_MAPPING_STYLE;
            else if (flow == 0 && strncmp(line+5, "[]", 2) == 0)
                style = YAML_FLOW_SEQUENCE_STYLE;
            ok = yaml_sequence_start_event_initialize(&event, (yaml_char_t *)
                                                      get_anchor('&', line, anchor), (yaml_char_t *)
                                                      get_tag(line, tag), 0, style);
        }
        else if (strncmp(line, "-SEQ", 4) == 0) {
            ok = yaml_sequence_end_event_initialize(&event);
        }
        else if (strncmp(line, "=VAL", 4) == 0) {
            static char value[65536];
            int style;
            int length;

            length = get_value(line, value, &style);
            implicit = (get_tag(line, tag) == NULL);

            ok = yaml_scalar_event_initialize(&event, (yaml_char_t *)
                                              get_anchor('&', line, anchor), (yaml_char_t *) get_tag(line, tag), (yaml_char_t *) value, length, implicit, implicit, style);
        }
        else if (strncmp(line, "=ALI", 4) == 0) {
            ok = yaml_alias_event_initialize(&event, (yaml_char_t *)
                                             get_anchor('*', line, anchor)
                );
        }
        else {
            fprintf(stderr, "Unknown event: '%s'\n", line);
            fflush(stdout);
            return 1;
        }

        if (!ok)
            goto event_error;
        if (!yaml_emitter_emit(&emitter, &event))
            goto emitter_error;
    }

    assert(!fclose(input));
    yaml_emitter_delete(&emitter);
    fflush(stdout);

    return 0;

  emitter_error:
    switch (emitter.error) {
    case YAML_MEMORY_ERROR:
        fprintf(stderr, "Memory error: Not enough memory for emitting\n");
        break;
    case YAML_WRITER_ERROR:
        fprintf(stderr, "Writer error: %s\n", emitter.problem);
        break;
    case YAML_EMITTER_ERROR:
        fprintf(stderr, "Emitter error: %s\n", emitter.problem);
        break;
    default:
        /*
         * Couldn't happen. 
         */
        fprintf(stderr, "Internal error\n");
        break;
    }
    yaml_emitter_delete(&emitter);
    return 1;

  event_error:
    fprintf(stderr, "Memory error: Not enough memory for creating an event\n");
    yaml_emitter_delete(&emitter);
    return 1;
}

int get_line(FILE * input, char *line)
{
    char *newline;

    if (!fgets(line, 65536 - 1, input))
        return 0;

    if ((newline = strchr(line, '\n')) == NULL) {
        fprintf(stderr, "Line too long: '%s'", line);
        abort();
    }
    *newline = '\0';

    return 1;
}

char *get_anchor(char sigil, char *line, char *anchor)
{
    char *start;
    char *end;
    if ((start = strchr(line, sigil)) == NULL)
        return NULL;
    start++;
    if ((end = strchr(start, ' ')) == NULL)
        end = line + strlen(line);
    memcpy(anchor, start, end - start);
    anchor[end - start] = '\0';
    return anchor;
}

char *get_tag(char *line, char *tag)
{
    char *start;
    char *end;
    if ((start = strchr(line, '<')) == NULL)
        return NULL;
    if ((end = strchr(line, '>')) == NULL)
        return NULL;
    memcpy(tag, start + 1, end - start - 1);
    tag[end - start - 1] = '\0';
    return tag;
}

int get_value(char *line, char *value, int *style)
{
    int i = 0;
    char *c;
    char *start = NULL;
    char *end = line + strlen(line);

    for (c = line + 4; c < end; c++) {
        if (*c == ' ') {
            start = c + 1;
            if (*start == ':')
                *style = YAML_PLAIN_SCALAR_STYLE;
            else if (*start == '\'')
                *style = YAML_SINGLE_QUOTED_SCALAR_STYLE;
            else if (*start == '"')
                *style = YAML_DOUBLE_QUOTED_SCALAR_STYLE;
            else if (*start == '|')
                *style = YAML_LITERAL_SCALAR_STYLE;
            else if (*start == '>')
                *style = YAML_FOLDED_SCALAR_STYLE;
            else {
                start = NULL;
                continue;
            }
            start++;
            break;
        }
    }
    if (!start)
        abort();

    for (c = start; c < end; c++) {
        if (*c == '\\') {
            if (*++c == '\\')
                value[i++] = '\\';
            else if (*c == '0')
                value[i++] = '\0';
            else if (*c == 'b')
                value[i++] = '\b';
            else if (*c == 'n')
                value[i++] = '\n';
            else if (*c == 'r')
                value[i++] = '\r';
            else if (*c == 't')
                value[i++] = '\t';
            else if (*c == 'x') {
                char hx[3]; hx[0] = c[1]; hx[1] = c[2]; hx[2] = 0;
                value[i++] = (char)strtol(hx, NULL, 16);
                c += 2;
            }
            else
                abort();
        }
        else
            value[i++] = *c;
    }
    value[i] = '\0';
    return i;
}

int style_adj(int style, char *line) { return (strncmp(line, " 0 0 ?", 6) == 0 || strncmp(line, " 0 1 ?", 6) == 0 || strncmp(line, " 1 0 ?", 6) == 0 || strncmp(line, " 1 1 ?", 6) == 0) ? YAML_ANY_SCALAR_STYLE : style; }
int usage(int ret) {
    fprintf(stderr, "Usage: run-emitter-test-suite [--directive (1.1|1.2)] [--flow (on|off|keep)] [<input-file>]\n");
    return ret;
}
