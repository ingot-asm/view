// ============================================================================
//  The test app's "users" table: the Blade auth fixtures log in as user 1
//  (framework/Auth/Guard.<arch>.s). Pure data, shared by every architecture.
//
//  DEMO ONLY: the password is stored in plain text and compared in constant
//  time. A real application stores bcrypt/argon2 hashes.
//      email: demo@example.com   password: password
// ============================================================================
.include "ingot.inc"

SECTION_CSTRING
uf_id:     .asciz "id"
uf_name:   .asciz "name"
uf_email:  .asciz "email"

u1_id:     .asciz "1"
u1_name:   .asciz "Demo User"
u1_email:  .asciz "demo@example.com"
u1_pass:   .asciz "password"

SECTION_CONST
.p2align 3
_user_fields:
    .quad uf_id, uf_name, uf_email
_user_rows:
    .quad u1_id, u1_name, u1_email

users_table:
    .quad 1, USER_FIELDS, _user_fields, _user_rows
user_passwords:
    .quad u1_pass

USER_PROVIDER users_table, user_passwords
