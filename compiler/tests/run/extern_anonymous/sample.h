#pragma once
typedef struct {
	int kind;
	union {
		struct { short x, y; };
		int code;
		float amount;
	};
	struct { unsigned char level; long at; };
	const volatile char *volatile label;
} Sample;

int sample_same(Sample a, const Sample *b);
Sample sample_next(volatile Sample *e);
