void * _Nonnull vt_start(const char * _Nonnull host, const char * _Nonnull token, const char * _Nonnull pin);
void vt_send(void * _Nonnull client, const char * _Nonnull json);
char * _Nullable vt_next(void * _Nonnull client);
void vt_release(char * _Nonnull data);
void vt_stop(void * _Nonnull client);
