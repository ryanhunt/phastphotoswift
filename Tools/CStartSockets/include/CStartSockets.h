#pragma once
int start_open(const char *local, const char *scanner);
int start_exchange(const unsigned char *request, int size, unsigned char *reply, int capacity);
int start_poll(int milliseconds);
int start_read(int channel, unsigned char *buffer, int capacity);
int start_send(int channel, const unsigned char *buffer, int size);
void start_finish(void);
int scan_connect(void);
int scan_receive(unsigned char *buffer, int size);
int scan_write(const unsigned char *buffer, int size);
void scan_disconnect(void);
