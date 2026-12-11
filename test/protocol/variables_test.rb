# frozen_string_literal: true

require_relative "../support/protocol_test_case"

module DEBUGGER__
  class DAPArrayVariablesTest < ProtocolTestCase
    PROGRAM = <<~RUBY
      1| items = [10, nil, 30]
      2| items.instance_variable_set(:@tag, :sample)
      3| empty = []
      4| text = 'abc'
      5| __LINE__
    RUBY

    def test_array_children_and_paging
      run_protocol_scenario PROGRAM, cdp: false do
        req_add_breakpoint 5
        req_continue

        stack = send_dap_request 'stackTrace', threadId: 1
        frame_id = stack.dig(:body, :stackFrames, 0, :id)
        scopes = send_dap_request 'scopes', frameId: frame_id
        locals = request_variables(scopes.dig(:body, :scopes, 0, :variablesReference))
        items = locals.find { |variable| variable[:name] == 'items' }
        reference = items.fetch(:variablesReference)
        pages = [
          {},
          { filter: 'named' },
          { filter: 'indexed' },
          { filter: 'indexed', start: 1 },
          { filter: 'indexed', start: 1, count: 0 },
          { filter: 'indexed', start: 2, count: 10 },
          { filter: 'indexed', start: 3 },
          { filter: 'named', start: 1, count: 1 },
          { filter: 'named', start: 2 },
          { start: 1, count: 2 },
        ].map { |arguments| request_variables(reference, **arguments) }

        assert_equal [
          %w[#class @tag 0 1 2], %w[#class @tag], %w[0 1 2],
          %w[1 2], %w[1 2], %w[2], [], %w[@tag], [], %w[@tag 0],
        ], pages.map { |page| page.map { |variable| variable.fetch(:name) } }
        assert_equal %w[10 nil 30], pages[2].map { |variable| variable.fetch(:value) }
        assert_equal pages[1].size, items.fetch(:namedVariables)
        assert_equal pages[2].size, items.fetch(:indexedVariables)

        empty = locals.find { |variable| variable[:name] == 'empty' }
        assert_equal 1, empty.fetch(:namedVariables)
        assert_equal 0, empty.fetch(:indexedVariables)
        reference = empty.fetch(:variablesReference)
        assert_equal ['#class'], request_variables(reference).map { |variable| variable.fetch(:name) }
        assert_empty request_variables(reference, filter: 'indexed')

        reference = locals.find { |variable| variable[:name] == 'text' }.fetch(:variablesReference)
        assert_empty request_variables(reference, filter: 'indexed')

        invalid_page = send_custom_dap_request 'variables', variablesReference: reference, start: -1
        assert_equal false, invalid_page.fetch(:success)

        req_terminate_debuggee
      end
    end

    private

    def request_variables(reference, **arguments)
      response = send_dap_request 'variables', variablesReference: reference, **arguments
      assert_equal true, response.fetch(:success)
      response.fetch(:body).fetch(:variables)
    end
  end

  class DAPGlobalVariablesTest < ProtocolTestCase
    PROGRAM = <<~RUBY
      1| $a = 1
      2| $b = 2
      3| $c = 3
    RUBY

    def test_eval_evaluates_global_variables
      run_protocol_scenario PROGRAM, cdp: false do
        req_add_breakpoint 3
        req_continue

        globals = gather_variables(type: "globals")

        # User defined globals
        assert_includes(globals, { name: "$a", value: "1", type: "Integer", variablesReference: 0 })
        assert_includes(globals, { name: "$b", value: "2", type: "Integer", variablesReference: 0 })

        # Ruby defined globals
        assert_includes(globals, { name: "$VERBOSE", value: "false", type: "FalseClass", variablesReference: 0 })
        assert_includes(globals, { name: "$stdout", value: "#<IO:<STDOUT>>", type: "IO", variablesReference: 0 })

        req_terminate_debuggee
      end
    end
  end

  class CDPGlobalVariablesTest < ProtocolTestCase
    PROGRAM = <<~RUBY
      1| $a = 1
      2| $b = 2
      3| $c = 3
    RUBY

    def test_eval_evaluates_global_variables
      run_protocol_scenario PROGRAM, dap: false do
        req_add_breakpoint 3
        req_continue

        globals = gather_variables(type: "global")

        # User defined globals
        assert_includes(globals, { name: "$a", value: "1", type: "Number" })
        assert_includes(globals, { name: "$b", value: "2", type: "Number" })

        # Ruby defined globals
        assert_includes(globals, { name: "$VERBOSE", value: "false", type: "Boolean" })
        assert_includes(globals, { name: "$stdout", value: "#<IO:<STDOUT>>", type: "Object" })

        req_terminate_debuggee
      end
    end
  end

  class DAPInstanceVariableTest < ProtocolTestCase
    PROGRAM = <<~RUBY
      1| @a = 1
      2| @c = 3
      3| @b = 2
      4| __LINE__
    RUBY

    def test_ordering_instance_variables
      run_protocol_scenario PROGRAM, cdp: false do
        req_add_breakpoint 4
        req_continue

        locals = gather_variables

        variables_reference = locals.find { |local| local[:name] == "%self" }[:variablesReference]
        res = send_dap_request 'variables', variablesReference: variables_reference

        instance_vars = res.dig(:body, :variables)
        assert_equal instance_vars.map { |var| var[:name] }, ["#class", "@a", "@b", "@c"]

        req_terminate_debuggee
      end
    end
  end

  class DAPOverwrittenNameMethod < ProtocolTestCase
    PROGRAM = <<~RUBY
      1| class Foo
      2|   def self.name(value) end
      3| end
      4| f = Foo.new
      5| __LINE__
    RUBY

    def test_overwritten_name_method
      run_protocol_scenario PROGRAM, cdp: false do
        req_add_breakpoint 5
        req_continue

        locals = gather_variables

        variable_info = locals.find { |local| local[:name] == "f" }

        assert_match(/\#<Foo:.*>/, variable_info[:value])
        assert_equal "Foo", variable_info[:type]

        req_terminate_debuggee
      end
    end
  end

  class DAPOverwrittenClassMethod < ProtocolTestCase
    PROGRAM = <<~RUBY
      1| class Foo
      2|   def self.class(value) end
      3| end
      4| f = Foo.new
      5| __LINE__
    RUBY

    def test_overwritten_class_method
      run_protocol_scenario PROGRAM, cdp: false do
        req_add_breakpoint 5
        req_continue

        locals = gather_variables

        variable_info = locals.find { |local| local[:name] == "f" }
        assert_match(/\#<Foo:.*>/, variable_info[:value])
        assert_equal "Foo", variable_info[:type]

        req_terminate_debuggee
      end
    end
  end

  class DAPAnonymousClassInstance < ProtocolTestCase
    PROGRAM = <<~RUBY
      1| f = Class.new.new
      2| __LINE__
    RUBY

    def test_anonymous_class_instance
      run_protocol_scenario PROGRAM, cdp: false do
        req_add_breakpoint 2
        req_continue

        locals = gather_variables

        variable_info = locals.find { |local| local[:name] == "f" }
        assert_match(/\#<Class:.*>/, variable_info[:value])
        assert_match(/\#<Class:.*>/, variable_info[:type])

        req_terminate_debuggee
      end
    end
  end
end
