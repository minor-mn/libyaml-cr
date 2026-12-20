#include <yaml.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void esc(const unsigned char *s, size_t n) {
    size_t i;
    for (i = 0; i < n; i++) {
        unsigned char c = s[i];
        if (c == '\\') printf("\\\\");
        else if (c == '\n') printf("\\n");
        else if (c < 0x20 || c == 0x7f) printf("\\x%02X", c);
        else putchar(c);
    }
}
static void str(const char *name, const unsigned char *s) {
    if (s) { printf(" %s=[", name); esc(s, strlen((const char *)s)); printf("]"); }
}
static void marks(yaml_mark_t a, yaml_mark_t b) {
    printf(" @%zu:%zu:%zu-%zu:%zu:%zu", a.index, a.line, a.column, b.index, b.line, b.column);
}
void print_error(yaml_parser_t *p) {
    printf("ERROR type=%d", (int)p->error);
    if (p->problem) printf(" problem=[%s]", p->problem);
    if (p->error == YAML_READER_ERROR) printf(" offset=%zu value=%d", p->problem_offset, p->problem_value);
    else {
        printf(" pmark=%zu:%zu:%zu", p->problem_mark.index, p->problem_mark.line, p->problem_mark.column);
        if (p->context) printf(" context=[%s] cmark=%zu:%zu:%zu", p->context, p->context_mark.index, p->context_mark.line, p->context_mark.column);
    }
    printf("\n");
}
#ifndef NO_MAIN
int main(int argc, char **argv) {
    FILE *in = fopen(argv[1], "rb");
    yaml_parser_t parser; yaml_event_t e;
    yaml_parser_initialize(&parser);
    yaml_parser_set_input_file(&parser, in);
    while (1) {
        yaml_event_type_t type;
        if (!yaml_parser_parse(&parser, &e)) { print_error(&parser); return 0; }
        type = e.type;
        switch (type) {
        case YAML_STREAM_START_EVENT: printf("+STR enc=%d", (int)e.data.stream_start.encoding); break;
        case YAML_STREAM_END_EVENT: printf("-STR"); break;
        case YAML_DOCUMENT_START_EVENT: {
            yaml_tag_directive_t *t;
            printf("+DOC implicit=%d", e.data.document_start.implicit);
            if (e.data.document_start.version_directive)
                printf(" version=%d.%d", e.data.document_start.version_directive->major, e.data.document_start.version_directive->minor);
            for (t = e.data.document_start.tag_directives.start; t != e.data.document_start.tag_directives.end; t++) {
                str("handle", t->handle); str("prefix", t->prefix);
            }
            break;
        }
        case YAML_DOCUMENT_END_EVENT: printf("-DOC implicit=%d", e.data.document_end.implicit); break;
        case YAML_ALIAS_EVENT: printf("=ALI"); str("anchor", e.data.alias.anchor); break;
        case YAML_SCALAR_EVENT:
            printf("=VAL style=%d pi=%d qi=%d", (int)e.data.scalar.style, e.data.scalar.plain_implicit, e.data.scalar.quoted_implicit);
            str("anchor", e.data.scalar.anchor); str("tag", e.data.scalar.tag);
            printf(" value=["); esc(e.data.scalar.value, e.data.scalar.length); printf("]");
            break;
        case YAML_SEQUENCE_START_EVENT:
            printf("+SEQ style=%d implicit=%d", (int)e.data.sequence_start.style, e.data.sequence_start.implicit);
            str("anchor", e.data.sequence_start.anchor); str("tag", e.data.sequence_start.tag); break;
        case YAML_SEQUENCE_END_EVENT: printf("-SEQ"); break;
        case YAML_MAPPING_START_EVENT:
            printf("+MAP style=%d implicit=%d", (int)e.data.mapping_start.style, e.data.mapping_start.implicit);
            str("anchor", e.data.mapping_start.anchor); str("tag", e.data.mapping_start.tag); break;
        case YAML_MAPPING_END_EVENT: printf("-MAP"); break;
        default: printf("???");
        }
        marks(e.start_mark, e.end_mark);
        printf("\n");
        yaml_event_delete(&e);
        if (type == YAML_STREAM_END_EVENT) break;
    }
    return 0;
}
#endif
