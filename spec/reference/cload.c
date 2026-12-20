#define NO_MAIN
#include "cparse.c"

static int wr(void *data, unsigned char *buf, size_t n) { fwrite(buf, 1, n, stdout); return 1; }

/* usage: cload FILE [canonical] ; loads every document, prints the nodes, then dumps it. */
int main(int argc, char **argv) {
    FILE *in = fopen(argv[1], "rb");
    yaml_parser_t parser; yaml_emitter_t emitter; yaml_document_t doc;
    yaml_parser_initialize(&parser);
    yaml_parser_set_input_file(&parser, in);
    yaml_emitter_initialize(&emitter);
    yaml_emitter_set_output(&emitter, wr, NULL);
    if (argc > 2) yaml_emitter_set_canonical(&emitter, 1);
    while (1) {
        yaml_node_t *n; int i;
        if (!yaml_parser_load(&parser, &doc)) { print_error(&parser); return 0; }
        if (!yaml_document_get_root_node(&doc)) { printf("END\n"); break; }
        printf("DOC si=%d ei=%d", doc.start_implicit, doc.end_implicit);
        if (doc.version_directive) printf(" version=%d.%d", doc.version_directive->major, doc.version_directive->minor);
        { yaml_tag_directive_t *t; for (t = doc.tag_directives.start; t != doc.tag_directives.end; t++) { str("handle", t->handle); str("prefix", t->prefix); } }
        marks(doc.start_mark, doc.end_mark); printf("\n");
        for (i = 1; (n = yaml_document_get_node(&doc, i)); i++) {
            printf("  %d ", i);
            if (n->type == YAML_SCALAR_NODE) {
                printf("SCALAR style=%d", (int)n->data.scalar.style); str("tag", n->tag);
                printf(" value=["); esc(n->data.scalar.value, n->data.scalar.length); printf("]");
            } else if (n->type == YAML_SEQUENCE_NODE) {
                yaml_node_item_t *it;
                printf("SEQ style=%d", (int)n->data.sequence.style); str("tag", n->tag); printf(" items=");
                for (it = n->data.sequence.items.start; it < n->data.sequence.items.top; it++) printf("%d,", *it);
            } else {
                yaml_node_pair_t *p;
                printf("MAP style=%d", (int)n->data.mapping.style); str("tag", n->tag); printf(" pairs=");
                for (p = n->data.mapping.pairs.start; p < n->data.mapping.pairs.top; p++) printf("%d:%d,", p->key, p->value);
            }
            marks(n->start_mark, n->end_mark); printf("\n");
        }
        fflush(stdout);
        if (!yaml_emitter_dump(&emitter, &doc)) { printf("EMITTER ERROR [%s]\n", emitter.problem); return 0; }
        yaml_emitter_flush(&emitter);
        printf("<<<\n");
    }
    if (emitter.opened) { yaml_emitter_close(&emitter); yaml_emitter_flush(&emitter); }
    return 0;
}
