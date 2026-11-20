#include <errno.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "../test.h"

#include "trilogy/blocking.h"
#include "trilogy/client.h"
#include "trilogy/error.h"

#define do_connect(CONN)                                                                                               \
    do {                                                                                                               \
        int err = trilogy_init(CONN);                                                                                  \
        ASSERT_OK(err);                                                                                                \
        err = trilogy_connect(CONN, get_connopt());                                                                    \
        ASSERT_OK(err);                                                                                                \
    } while (0)

TEST test_stmt_prepare_send()
{
    trilogy_conn_t conn;

    do_connect(&conn);

    const char *sql = "SELECT ?";
    size_t sql_len = strlen(sql);

    int err = trilogy_stmt_prepare_send(&conn, sql, sql_len);
    while (err == TRILOGY_AGAIN) {
        err = wait_writable(&conn);
        ASSERT_OK(err);

        err = trilogy_flush_writes(&conn);
    }
    ASSERT_OK(err);

    trilogy_free(&conn);
    PASS();
}

TEST test_stmt_prepare_send_closed_socket()
{
    trilogy_conn_t conn;

    do_connect(&conn);

    close_socket(&conn);

    const char *sql = "SELECT ?";
    size_t sql_len = strlen(sql);

    int err = trilogy_stmt_prepare_send(&conn, sql, sql_len);
    ASSERT_ERR(TRILOGY_SYSERR, err);

    trilogy_free(&conn);
    PASS();
}

TEST test_stmt_prepare_recv()
{
    trilogy_conn_t conn;

    do_connect(&conn);

    const char *sql = "SELECT ?";
    size_t sql_len = strlen(sql);

    int err = trilogy_stmt_prepare_send(&conn, sql, sql_len);
    while (err == TRILOGY_AGAIN) {
        err = wait_writable(&conn);
        ASSERT_OK(err);

        err = trilogy_flush_writes(&conn);
    }
    ASSERT_OK(err);

    trilogy_stmt_t stmt;

    err = trilogy_stmt_prepare_recv(&conn, &stmt);
    while (err == TRILOGY_AGAIN) {
        err = wait_readable(&conn);
        ASSERT_OK(err);

        err = trilogy_stmt_prepare_recv(&conn, &stmt);
    }
    ASSERT_OK(err);

    ASSERT_EQ(1, stmt.parameter_count);

    trilogy_column_packet_t params[1];

    for (uint64_t i = 0; i < stmt.parameter_count; i++) {
        trilogy_column_packet_t *param = &params[i];

        err = trilogy_read_full_column(&conn, param);

        if (err < 0) {
            return err;
        }
    }

    ASSERT_EQ(1, stmt.column_count);

    trilogy_column_packet_t column_defs[1];

    for (uint64_t i = 0; i < stmt.column_count; i++) {
        trilogy_column_packet_t *column = &column_defs[i];

        err = trilogy_read_full_column(&conn, column);

        if (err < 0) {
            return err;
        }
    }

    trilogy_free(&conn);
    PASS();
}

TEST test_stmt_prepare_spanning_protocol_packets()
{
    trilogy_conn_t admin;
    do_connect(&admin);
    uint64_t count;
    const char *get_max = "SELECT @@GLOBAL.max_allowed_packet";
    ASSERT_EQ(TRILOGY_HAVE_RESULTS, trilogy_query(&admin, get_max, strlen(get_max), &count));
    trilogy_column_t column;
    ASSERT_OK(trilogy_read_full_column(&admin, &column));
    trilogy_value_t value;
    ASSERT_OK(trilogy_read_full_row(&admin, &value));
    char restore[96];
    int restore_len = snprintf(restore, sizeof(restore), "SET GLOBAL max_allowed_packet = %.*s",
                               (int)value.data_len, (const char *)value.data);
    ASSERT_EQ(TRILOGY_EOF, trilogy_read_full_row(&admin, &value));
    const char *set_max = "SET GLOBAL max_allowed_packet = 33554432";
    ASSERT_OK(trilogy_query(&admin, set_max, strlen(set_max), &count));

    trilogy_conn_t conn;
    do_connect(&conn);
    const size_t sizes[] = {0xFFFFFF - 1, 0xFFFFFF, 17 * 1024 * 1024};
    for (size_t i = 0; i < sizeof(sizes) / sizeof(sizes[0]); i++) {
        size_t len = sizes[i];
        char *sql = malloc(len);
        ASSERT(sql != NULL);
        memset(sql, 'x', len);
        memcpy(sql, "SELECT 1 /*", 11);
        memcpy(sql + len - 2, "*/", 2);
        trilogy_stmt_t stmt;
        int rc = trilogy_stmt_prepare_send(&conn, sql, len);
        free(sql);
        while (rc == TRILOGY_AGAIN) {
            ASSERT_OK(wait_writable(&conn));
            rc = trilogy_flush_writes(&conn);
        }
        ASSERT_OK(rc);
        rc = trilogy_stmt_prepare_recv(&conn, &stmt);
        while (rc == TRILOGY_AGAIN) {
            ASSERT_OK(wait_readable(&conn));
            rc = trilogy_stmt_prepare_recv(&conn, &stmt);
        }
        ASSERT_OK(rc);
        ASSERT_EQ(0, stmt.parameter_count);
        ASSERT_EQ(1, stmt.column_count);
        ASSERT_OK(trilogy_read_full_column(&conn, &column));
        ASSERT_OK(trilogy_stmt_close(&conn, &stmt));
        ASSERT_OK(trilogy_ping(&conn));
    }
    trilogy_free(&conn);
    ASSERT_OK(trilogy_query(&admin, restore, (size_t)restore_len, &count));
    trilogy_free(&admin);
    PASS();
}

TEST test_stmt_prepare_recv_closed_socket()
{
    trilogy_conn_t conn;

    do_connect(&conn);

    const char *sql = "SELECT ?";
    size_t sql_len = strlen(sql);

    int err = trilogy_stmt_prepare_send(&conn, sql, sql_len);
    while (err == TRILOGY_AGAIN) {
        err = wait_writable(&conn);
        ASSERT_OK(err);

        err = trilogy_flush_writes(&conn);
    }
    ASSERT_OK(err);

    close_socket(&conn);

    trilogy_stmt_t stmt;

    err = trilogy_stmt_prepare_recv(&conn, &stmt);
    ASSERT_ERR(TRILOGY_SYSERR, err);

    trilogy_free(&conn);
    PASS();
}

int client_stmt_prepare_test()
{
    RUN_TEST(test_stmt_prepare_send);
    RUN_TEST(test_stmt_prepare_send_closed_socket);
    RUN_TEST(test_stmt_prepare_recv);
    RUN_TEST(test_stmt_prepare_spanning_protocol_packets);
    RUN_TEST(test_stmt_prepare_recv_closed_socket);

    return 0;
}
