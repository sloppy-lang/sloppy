/* Where a picture has ink in a rectangle, as `top bottom left right`, inclusive. Ink is what's far from the colour in the rectangle's corner. */
#include <SDL3/SDL.h>
#include <stdio.h>
#include <stdlib.h>

int main(int argc, char **argv) {
    if (argc != 6) return 2;
    SDL_Surface *loaded = SDL_LoadPNG(argv[1]);
    SDL_Surface *picture = loaded ? SDL_ConvertSurface(loaded, SDL_PIXELFORMAT_ARGB8888) : NULL;
    if (!picture) {
        fprintf(stderr, "%s: %s\n", argv[1], SDL_GetError());
        return 2;
    }
    const int x0 = atoi(argv[2]), y0 = atoi(argv[3]), x1 = atoi(argv[4]), y1 = atoi(argv[5]);
    if (x0 < 0 || y0 < 0 || x1 > picture->w || y1 > picture->h || x0 >= x1 || y0 >= y1) return 2;
    #define AT(x, y) (((const Uint32 *)((const char *)picture->pixels + (y) * picture->pitch))[x])
    const Uint32 corner = AT(x0, y0);
    int top = -1, bottom = -1, left = -1, right = -1;
    for (int y = y0; y < y1; y++) {
        for (int x = x0; x < x1; x++) {
            int distance = 0;
            for (int shift = 0; shift < 24; shift += 8) distance += abs((int)((AT(x, y) >> shift) & 255) - (int)((corner >> shift) & 255));
            if (distance < 40) continue;
            if (top < 0) top = y;
            bottom = y;
            if (left < 0 || x < left) left = x;
            if (x > right) right = x;
        }
    }
    printf("%d %d %d %d\n", top, bottom, left, right);
    SDL_DestroySurface(picture);
    SDL_DestroySurface(loaded);
    return 0;
}
