// The runtime's state put wrong on purpose, one way a function, to see that it stops there and says where.
#ifndef BROKEN_H
#define BROKEN_H
void broken_channel(void);   // a channel that counts more than it holds
void broken_scope(void);     // a scope with none left by its count, and one still on its list
void broken_descriptor(void); // a wait on what a failed call gave back
void broken_freed(void);     // a retain of something already freed
void broken_length(void);    // a string with a length that came out negative
#endif
