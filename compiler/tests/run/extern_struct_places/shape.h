typedef struct { float x, y; int n; char tag[3]; } Mark;
typedef struct { long id; double at; } Spot;
Mark mark_next(Mark a);
int mark_split(Mark a, Mark *half);
Spot spot_slow(Spot a);
