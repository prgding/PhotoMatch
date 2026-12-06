#ifndef LOCAL_MATCHER_H
#define LOCAL_MATCHER_H
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
typedef struct LMMatch {
    float loss;
    float similarity;
    float x, y, width, height; // Normalized image coordinates, top-left origin.
    float colorLoss, structureLoss;
} LMMatch;
void *lm_create_query(const uint8_t *rgba, int width, int height, int bytesPerRow);
void lm_destroy_query(void *query);
LMMatch lm_scan(const void *query, const uint8_t *rgba, int width, int height, int bytesPerRow);
LMMatch lm_refine(const void *query, const uint8_t *rgba, int width, int height, int bytesPerRow, LMMatch previous);
#ifdef __cplusplus
}
#endif
#endif
