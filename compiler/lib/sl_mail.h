/* What `import std/mail` keeps in C. See lib/mail.slop. */
#ifndef SL_MAIL_H
#define SL_MAIL_H

#include "sloppy.h"

enum { SL_MAIL_7BIT, SL_MAIL_8BIT, SL_MAIL_ENCODE }; /* what `sl_mail_kind` says a body can go as */

SlString *sl_mail_base64(const SlString *data, bool lines); /* with `\r\n` after every 76 characters when `lines` says so */
SlString *sl_mail_from_base64(const SlString *text); /* as text, with U+FFFD for what isn't UTF-8, or NULL if it isn't base64; line breaks and spaces are skipped */
SlString *sl_mail_crlf(const SlString *text);
int64_t sl_mail_kind(const SlString *text);
SlString *sl_mail_quoted_printable(const SlString *text);
SlString *sl_mail_encoded_words(const SlString *text); /* separated by spaces, for `sl_mail_fold` to break between */
SlString *sl_mail_fold(const SlString *header); /* ends with `\r\n` */
SlString *sl_mail_dot_stuff(const SlString *message); /* ends with `.\r\n` */
SlString *sl_mail_parameter(const SlString *name, const SlString *value); /* `name="value"`, or RFC 2231's form for what can't be quoted */
SlString *sl_mail_date(void); /* now, as RFC 5322 writes it, in UTC */

#endif
