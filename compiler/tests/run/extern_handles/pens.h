#pragma once
typedef struct pen pen;
pen *pen_new(int ink);
int pen_ink(const pen *p);
int pen_or_none(const pen *p);
int pen_both(const pen *a, const pen *b);
void pen_free(pen *p);
