#ifndef RAIN_ADBLOCK_H
#define RAIN_ADBLOCK_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

char *rain_adblock_convert_to_content_blocking(const char *list, size_t len, uint32_t *out_rule_count);

typedef struct RainEngine RainEngine;

RainEngine *rain_engine_create(const char *list, size_t len);
/* TRUSTED is the only supported permission bit. Old create() grants no bits.
 * Arrays contain count elements; UTF-8 buffers have lens[i] bytes. All are
 * borrowed only for the call. count == 0 accepts NULL arrays. Returns NULL on
 * invalid input. Caller owns the result and must call rain_engine_destroy. */
#define RAIN_PERMISSION_TRUSTED (1u << 0)
RainEngine *rain_engine_create_lists(const char *const *texts, const size_t *lens,
                                     const uint8_t *masks, size_t count);
RainEngine *rain_engine_deserialize(const uint8_t *bytes, size_t len);
uint8_t *rain_engine_serialize(const RainEngine *e, size_t *out_len);
bool rain_engine_use_resources_json(RainEngine *e, const char *json, size_t len);
char *rain_engine_url_cosmetic_resources(const RainEngine *e, const char *url, size_t len);
char *rain_engine_hidden_class_id_selectors(const RainEngine *e, const char *classes_json, size_t classes_len,
                                            const char *ids_json, size_t ids_len,
                                            const char *exceptions_json, size_t exceptions_len);
bool rain_engine_should_block(const RainEngine *e, const char *url, size_t url_len,
                              const char *source_url, size_t source_len,
                              const char *request_type, size_t type_len);
void rain_engine_destroy(RainEngine *e);
void rain_adblock_free_string(char *s);
void rain_adblock_free_bytes(uint8_t *b, size_t len);
const char *rain_adblock_version(void);

#ifdef __cplusplus
}
#endif

#endif
