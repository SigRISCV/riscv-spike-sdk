#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <libxml/parser.h>
#include <libxml/tree.h>
#include <libxml/xpath.h>
#include <libxml/SAX2.h>

static uint64_t fnv1a_update(uint64_t h, const void *data, size_t len) {
    const unsigned char *p = (const unsigned char *)data;
    for (size_t i = 0; i < len; i++) {
        h ^= (uint64_t)p[i];
        h *= 1099511628211ULL;
    }
    return h;
}

typedef struct {
    uint64_t elems;
    uint64_t attrs;
    uint64_t chars;
    uint64_t hash;
} sax_state_t;

static void sax_start_elem_ns(void *ctx, const xmlChar *localname,
                              const xmlChar *prefix, const xmlChar *URI,
                              int nb_namespaces, const xmlChar **namespaces,
                              int nb_attributes, int nb_defaulted,
                              const xmlChar **attributes) {
    (void)prefix; (void)URI; (void)nb_namespaces; (void)namespaces;
    (void)nb_defaulted; (void)attributes;
    sax_state_t *st = (sax_state_t *)ctx;
    st->elems++;
    st->attrs += (uint64_t)nb_attributes;
    if (localname)
        st->hash = fnv1a_update(st->hash, localname, strlen((const char *)localname));
}

static void sax_characters(void *ctx, const xmlChar *ch, int len) {
    sax_state_t *st = (sax_state_t *)ctx;
    if (len > 0) {
        st->chars += (uint64_t)len;
        st->hash = fnv1a_update(st->hash, ch, (size_t)len);
    }
}

static char *generate_xml(int records, size_t *out_len) {
    size_t cap = (size_t)records * 320 + 4096;
    char *buf = (char *)malloc(cap);
    if (!buf) {
        fprintf(stderr, "malloc failed\n");
        exit(2);
    }
    size_t pos = 0;
    const char *tiers[4] = {"bronze", "silver", "gold", "platinum"};
    pos += (size_t)snprintf(buf + pos, cap - pos,
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        "<catalog xmlns:meta=\"http://example.invalid/meta\" version=\"2.13\">\n");
    for (int i = 0; i < records; i++) {
        if (pos + 512 > cap) {
            cap *= 2;
            char *nb = (char *)realloc(buf, cap);
            if (!nb) { free(buf); exit(2); }
            buf = nb;
        }
        int score = (i * 37 + 13) % 1000;
        int val = (i * 17 + 5) % 250;
        int grp = i % 16;
        const char *active = (i % 3 != 0) ? "true" : "false";
        const char *tier = tiers[i % 4];
        pos += (size_t)snprintf(buf + pos, cap - pos,
            "  <record id=\"%d\" group=\"%d\" active=\"%s\" tier=\"%s\">\n"
            "    <meta:name>item-%05d</meta:name>\n"
            "    <score>%d</score>\n"
            "    <value>%d</value>\n"
            "    <tags><tag weight=\"%d\">t%d</tag><tag weight=\"%d\">g%d</tag></tags>\n"
            "    <note><![CDATA[rec:%d:val:%d]]></note>\n"
            "  </record>\n",
            i, grp, active, tier, i, score, val,
            (i % 4) + 1, i % 11, ((i + 2) % 4) + 1, grp, i, val);
    }
    pos += (size_t)snprintf(buf + pos, cap - pos, "</catalog>\n");
    *out_len = pos;
    return buf;
}

int main(int argc, char **argv) {
    int records = (argc > 1) ? atoi(argv[1]) : 2000;
    int rounds  = (argc > 2) ? atoi(argv[2]) : 2;
    if (records <= 0 || rounds <= 0) {
        fprintf(stderr, "usage: %s [records] [rounds]\n", argv[0]);
        return 2;
    }

    xmlInitParser();
    size_t xml_len = 0;
    char *xml_buf = generate_xml(records, &xml_len);

    uint64_t total_checksum = 14695981039346656037ULL;
    uint64_t total_matches = 0;
    uint64_t total_dump_bytes = 0;
    uint64_t total_sax_elems = 0;

    for (int r = 0; r < rounds; r++) {
        /* 1. DOM parse */
        xmlDocPtr doc = xmlReadMemory(xml_buf, (int)xml_len, "bench.xml", NULL,
                                      XML_PARSE_NONET | XML_PARSE_NOBLANKS);
        if (!doc) {
            fprintf(stderr, "xmlReadMemory failed\n");
            return 1;
        }

        /* 2. DOM traversal + attribute/content inspection */
        xmlNodePtr root = xmlDocGetRootElement(doc);
        uint64_t dom_nodes = 0;
        for (xmlNodePtr cur = root ? root->children : NULL; cur; cur = cur->next) {
            if (cur->type != XML_ELEMENT_NODE) continue;
            dom_nodes++;
            xmlChar *tier = xmlGetProp(cur, (const xmlChar *)"tier");
            if (tier) {
                total_checksum = fnv1a_update(total_checksum, tier, strlen((const char *)tier));
                xmlFree(tier);
            }
            for (xmlNodePtr ch = cur->children; ch; ch = ch->next) {
                if (ch->type == XML_ELEMENT_NODE && ch->name) {
                    total_checksum = fnv1a_update(total_checksum, ch->name, strlen((const char *)ch->name));
                }
            }
        }
        if (dom_nodes != (uint64_t)records) {
            fprintf(stderr, "DOM node count mismatch: %llu != %d\n",
                    (unsigned long long)dom_nodes, records);
            return 1;
        }

        /* 3. XPath queries */
        xmlXPathContextPtr xpctx = xmlXPathNewContext(doc);
        if (!xpctx) { fprintf(stderr, "xmlXPathNewContext failed\n"); return 1; }

        xmlXPathCompExprPtr q1 = xmlXPathCompile(
            (const xmlChar *)"//record[@active='true' and number(score) >= 500]/value");
        xmlXPathCompExprPtr q2 = xmlXPathCompile(
            (const xmlChar *)"//record[@tier='gold']/tags/tag[@weight='3']");
        xmlXPathCompExprPtr q3 = xmlXPathCompile(
            (const xmlChar *)"sum(//record[@group='7']/value)");
        if (!q1 || !q2 || !q3) { fprintf(stderr, "xmlXPathCompile failed\n"); return 1; }

        xmlXPathObjectPtr r1 = xmlXPathCompiledEval(q1, xpctx);
        if (r1 && r1->nodesetval) {
            total_matches += (uint64_t)r1->nodesetval->nodeNr;
            for (int i = 0; i < r1->nodesetval->nodeNr; i++) {
                xmlChar *txt = xmlNodeGetContent(r1->nodesetval->nodeTab[i]);
                if (txt) {
                    total_checksum = fnv1a_update(total_checksum, txt, strlen((const char *)txt));
                    xmlFree(txt);
                }
            }
        }
        xmlXPathFreeObject(r1);

        xmlXPathObjectPtr r2 = xmlXPathCompiledEval(q2, xpctx);
        if (r2 && r2->nodesetval) {
            total_matches += (uint64_t)r2->nodesetval->nodeNr;
        }
        xmlXPathFreeObject(r2);

        xmlXPathObjectPtr r3 = xmlXPathCompiledEval(q3, xpctx);
        if (r3) {
            long long s = (long long)(r3->floatval + 0.5);
            total_checksum = fnv1a_update(total_checksum, &s, sizeof(s));
        }
        xmlXPathFreeObject(r3);

        xmlXPathFreeCompExpr(q1);
        xmlXPathFreeCompExpr(q2);
        xmlXPathFreeCompExpr(q3);
        xmlXPathFreeContext(xpctx);

        /* 4. DOM mutation + serialization */
        xmlNodePtr digest = xmlNewChild(root, NULL, (const xmlChar *)"digest",
                                        (const xmlChar *)"verified");
        xmlNewProp(digest, (const xmlChar *)"round", (const xmlChar *)(r == 0 ? "0" : "1"));
        xmlChar *dump = NULL;
        int dump_len = 0;
        xmlDocDumpMemory(doc, &dump, &dump_len);
        if (!dump || dump_len <= 0) {
            fprintf(stderr, "xmlDocDumpMemory failed\n");
            return 1;
        }
        total_dump_bytes += (uint64_t)dump_len;
        total_checksum = fnv1a_update(total_checksum, dump, (size_t)dump_len);
        xmlFree(dump);
        xmlFreeDoc(doc);

        /* 5. SAX2 streaming parse (with function pointer callbacks) */
        xmlSAXHandler sax;
        memset(&sax, 0, sizeof(sax));
        sax.initialized = XML_SAX2_MAGIC;
        sax.startElementNs = sax_start_elem_ns;
        sax.characters = sax_characters;
        sax_state_t st = {0, 0, 0, 14695981039346656037ULL};
        if (xmlSAXUserParseMemory(&sax, &st, xml_buf, (int)xml_len) != 0) {
            fprintf(stderr, "xmlSAXUserParseMemory failed\n");
            return 1;
        }
        total_sax_elems += st.elems;
        total_checksum ^= st.hash;
    }

    free(xml_buf);
    xmlCleanupParser();

    printf("APP_OK libxml2 records=%d rounds=%d matches=%llu sax_elems=%llu bytes=%llu checksum=%016llx\n",
           records, rounds,
           (unsigned long long)total_matches,
           (unsigned long long)total_sax_elems,
           (unsigned long long)total_dump_bytes,
           (unsigned long long)total_checksum);
    return 0;
}
