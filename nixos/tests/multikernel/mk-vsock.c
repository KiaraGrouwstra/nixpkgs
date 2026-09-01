/*
 * Minimal AF_VSOCK probe for the multikernel transport.
 *
 * The multikernel transport is not selected automatically, so both ends must
 * ask for it with SO_VM_SOCKETS_TRANSPORT before they connect or bind. No
 * general purpose tool does that, which is why this program exists.
 *
 *   mk-vsock listen  <port> <payload>   write PAYLOAD to the first client
 *   mk-vsock connect <cid> <port>       write what the server sends to stdout
 *
 * A multikernel instance has the context id of its instance id. The host has
 * VMADDR_CID_HOST (2).
 */
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/socket.h>
#include <linux/vm_sockets.h>

/* From the fork's include/uapi/linux/vm_sockets.h. Older headers lack them. */
#ifndef SO_VM_SOCKETS_TRANSPORT
#define SO_VM_SOCKETS_TRANSPORT 9
#endif
#ifndef VSOCK_TRANSPORT_MULTIKERNEL
#define VSOCK_TRANSPORT_MULTIKERNEL 1
#endif

static int mk_socket(void)
{
	int transport = VSOCK_TRANSPORT_MULTIKERNEL;
	int fd = socket(AF_VSOCK, SOCK_STREAM, 0);

	if (fd < 0) {
		perror("socket(AF_VSOCK)");
		return -1;
	}

	/* The option level is AF_VSOCK, not SOL_SOCKET. */
	if (setsockopt(fd, AF_VSOCK, SO_VM_SOCKETS_TRANSPORT, &transport,
		       sizeof(transport)) < 0) {
		perror("setsockopt(SO_VM_SOCKETS_TRANSPORT)");
		close(fd);
		return -1;
	}

	return fd;
}

static int do_listen(unsigned int port, const char *payload)
{
	struct sockaddr_vm addr;
	int fd = mk_socket();
	int client;

	if (fd < 0)
		return 1;

	memset(&addr, 0, sizeof(addr));
	addr.svm_family = AF_VSOCK;
	addr.svm_cid = VMADDR_CID_ANY;
	addr.svm_port = port;

	if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
		perror("bind");
		return 1;
	}

	if (listen(fd, 1) < 0) {
		perror("listen");
		return 1;
	}

	for (;;) {
		client = accept(fd, NULL, NULL);
		if (client < 0) {
			if (errno == EINTR)
				continue;
			perror("accept");
			return 1;
		}

		if (write(client, payload, strlen(payload)) < 0)
			perror("write");
		close(client);
	}
}

static int do_connect(unsigned int cid, unsigned int port)
{
	struct sockaddr_vm addr;
	char buf[512];
	ssize_t got;
	int fd = mk_socket();

	if (fd < 0)
		return 1;

	memset(&addr, 0, sizeof(addr));
	addr.svm_family = AF_VSOCK;
	addr.svm_cid = cid;
	addr.svm_port = port;

	if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
		perror("connect");
		return 1;
	}

	while ((got = read(fd, buf, sizeof(buf))) > 0) {
		if (write(STDOUT_FILENO, buf, (size_t)got) < 0) {
			perror("write");
			return 1;
		}
	}

	if (got < 0) {
		perror("read");
		return 1;
	}

	close(fd);
	return 0;
}

int main(int argc, char **argv)
{
	if (argc == 4 && strcmp(argv[1], "listen") == 0)
		return do_listen((unsigned int)strtoul(argv[2], NULL, 0),
				 argv[3]);

	if (argc == 4 && strcmp(argv[1], "connect") == 0)
		return do_connect((unsigned int)strtoul(argv[2], NULL, 0),
				  (unsigned int)strtoul(argv[3], NULL, 0));

	fprintf(stderr,
		"usage: mk-vsock listen <port> <payload>\n"
		"       mk-vsock connect <cid> <port>\n");
	return 2;
}
