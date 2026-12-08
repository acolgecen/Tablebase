char *tablebase_call(const char *window, const char *request);
char *tablebase_verify_update(const char *path, const char *key, const char *signature, const char *version);
void tablebase_free(char *response);
