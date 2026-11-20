# frozen_string_literal: true

class Trilogy
  # A server-side prepared statement, created with Trilogy#prepare.
  #
  # A statement belongs to the connection that prepared it. Close it with
  # #close when you're done. A statement that is garbage collected without
  # being closed is closed on the server the next time its connection runs a
  # command. Statements are released by the server when their connection is
  # closed, after which #closed? is true.
  class Statement
    # Executes the statement with the given bind parameters and returns a
    # Trilogy::Result.
    #
    #   stmt = client.prepare("SELECT * FROM users WHERE id >= ? AND name LIKE ?")
    #   stmt.execute(1, "Joe%")
    def execute(*binds)
      connection.__send__(:_stmt_execute, self, binds)
    end

    # Closes the statement. If the connection has unread results, the server-side
    # close is deferred until the next command. Closing an already closed statement
    # or a statement whose connection has been closed does nothing.
    def close
      connection.__send__(:_stmt_close, self)
    end
  end
end
