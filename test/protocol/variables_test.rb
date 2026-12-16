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

  class DAPNamedVariablesTest < ProtocolTestCase
    PROGRAM = <<~RUBY
      1| hash = {a: 1}
      2| empty_hash = {}
      3| string = 'abc'
      4| long_string = 'x' * 400
      5| struct = Struct.new(:value).new(1)
      6| klass = String
      7| range = 1..3
      8| object = Object.new
      9| object.instance_variable_set(:@value, 1)
     10| falsy = false
     11| nothing = nil
     12| __LINE__
    RUBY

    def test_named_counts_match_returned_children
      run_protocol_scenario PROGRAM, cdp: false do
        req_add_breakpoint 12
        req_continue

        locals_scope = scopes.find { |scope| scope[:presentationHint] == 'locals' }
        locals = variables(locals_scope.fetch(:variablesReference))
        by_name = locals.to_h { |variable| [variable.fetch(:name), variable] }
        {
          'hash' => %w[#class :a],
          'empty_hash' => %w[#class],
          'string' => %w[#class #length #encoding],
          'long_string' => %w[#class #length #encoding #dump],
          'struct' => %w[#class value],
          'klass' => %w[#class %ancestors],
          'range' => %w[#class #begin #end],
          'object' => %w[#class @value],
          'falsy' => %w[#class],
          'nothing' => %w[#class],
        }.each do |name, expected|
          parent = by_name.fetch(name)
          assert_equal expected.size, parent.fetch(:namedVariables), name
          children = variables(parent.fetch(:variablesReference), filter: 'named')
          assert_equal expected, children.map { |child| child.fetch(:name) }, name
          if name == 'long_string'
            assert_equal 0, children.last.fetch(:variablesReference)
            assert_equal 0, children.last.fetch(:namedVariables)
          end
        end

        req_terminate_debuggee
      end
    end

    def test_named_variables_and_scope_paging
      run_protocol_scenario PROGRAM, cdp: false do
        req_add_breakpoint 12
        req_continue

        locals_scope, globals_scope = scopes
        locals = variables(locals_scope.fetch(:variablesReference))
        hash = locals.find { |variable| variable[:name] == 'hash' }
        [locals_scope, globals_scope, hash].each do |parent|
          reference = parent.fetch(:variablesReference)
          all = variables(reference).map { |variable| variable.fetch(:name) }
          assert_equal all.size, parent.fetch(:namedVariables)
          assert_equal all[1, 1], variables(reference, filter: 'named', start: 1, count: 1).map { |variable| variable.fetch(:name) }
          assert_equal all.drop(1), variables(reference, start: 1, count: 0).map { |variable| variable.fetch(:name) }
          assert_empty variables(reference, start: all.size + 1)
          assert_empty variables(reference, filter: 'indexed')
        end

        req_terminate_debuggee
      end
    end

    def test_invalid_variable_references_leave_session_usable
      run_protocol_scenario PROGRAM, cdp: false do
        req_add_breakpoint 12
        req_continue

        locals_scope = scopes.first
        [0, 2**31 - 1].each do |reference|
          response = send_custom_dap_request 'variables', variablesReference: reference
          assert_equal 'variables', response.fetch(:command)
          assert_equal false, response.fetch(:success)
        end

        locals = variables(locals_scope.fetch(:variablesReference))
        assert_includes locals.map { |variable| variable.fetch(:name) }, 'hash'

        req_terminate_debuggee
      end
    end

    def test_frame_and_variable_references_expire_after_continue
      run_protocol_scenario PROGRAM, cdp: false do
        req_add_breakpoint 2
        req_add_breakpoint 12
        req_continue

        old_frame = top_frame_id
        old_scope = scopes.first.fetch(:variablesReference)
        old_hash = variables(old_scope).find { |variable| variable[:name] == 'hash' }.fetch(:variablesReference)
        assert_includes variables(old_hash).map { |variable| variable[:name] }, ':a'
        evaluated = send_dap_request 'evaluate', expression: '[[42]]'
        evaluation_ref = evaluated.dig(:body, :variablesReference)
        nested_ref = variables(evaluation_ref, filter: 'indexed').first.fetch(:variablesReference)

        req_continue
        assert_not_equal old_frame, top_frame_id
        new_scope = scopes.first.fetch(:variablesReference)
        [old_scope, old_hash].each do |reference|
          response = send_custom_dap_request 'variables', variablesReference: reference
          assert_equal false, response.fetch(:success)
        end
        response = send_custom_dap_request 'scopes', frameId: old_frame
        assert_equal false, response.fetch(:success)
        assert_includes variables(new_scope).map { |variable| variable[:name] }, 'hash'
        assert_equal '42', variables(nested_ref, filter: 'indexed').first.fetch(:value)

        req_terminate_debuggee
      end
    end

    private

    def scopes
      send_dap_request('scopes', frameId: top_frame_id).fetch(:body).fetch(:scopes)
    end

    def top_frame_id
      stack = send_dap_request 'stackTrace', threadId: 1
      stack.dig(:body, :stackFrames, 0, :id)
    end

    def variables(reference, **arguments)
      response = send_dap_request 'variables', variablesReference: reference, **arguments
      assert_equal true, response.fetch(:success)
      response.fetch(:body).fetch(:variables)
    end
  end

  class DAPOverriddenCollectionMethodsTest < ProtocolTestCase
    PROGRAM = <<~RUBY
      1| class H < Hash; def each_pair; raise 'each_pair'; end; def size; raise 'size'; end; end
      2| class A < Array; def size; raise 'size'; end; def [](i); raise '[]'; end; end
      3| S = Struct.new(:value) { def each_pair; raise 'each_pair'; end; def size; raise 'size'; end }
      4| hash = H[answer: 42]
      5| array = A[7]
      6| struct = S.new(1)
      7| __LINE__
    RUBY

    def test_variables_do_not_call_overridden_collection_methods
      run_protocol_scenario PROGRAM, cdp: false do
        req_add_breakpoint 7
        req_continue

        frame_id = send_dap_request('stackTrace', threadId: 1).dig(:body, :stackFrames, 0, :id)
        scope = send_dap_request('scopes', frameId: frame_id).dig(:body, :scopes, 0, :variablesReference)
        locals = variables(scope).to_h { |variable| [variable.fetch(:name), variable] }
        {
          'hash' => [['#class', 'H'], [':answer', '42']],
          'array' => [['#class', 'A'], ['0', '7']],
          'struct' => [['#class', 'S'], ['value', '1']],
        }.each do |name, expected|
          children = variables(locals.fetch(name).fetch(:variablesReference))
          assert_equal expected, children.map { |child| [child.fetch(:name), child.fetch(:value)] }, name
        end

        req_terminate_debuggee
      end
    end

    private

    def variables(reference)
      response = send_dap_request 'variables', variablesReference: reference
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
