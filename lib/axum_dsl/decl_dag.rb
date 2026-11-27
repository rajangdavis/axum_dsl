# frozen_string_literal: true

module AxumDsl
  # The order of declarations. A few declarations name another one (an `include` its concern, a `before` its def, a helper the
  # helpers it calls, a nested params group its inner group, a `current` the currents it reads). The reader collects each as a Node
  # with the (kind, name) it requires, and `sort` puts every node after what it requires. The tie-break is the order the reader found
  # the nodes in (path, then line), so a program that already has every name above its use sorts to itself.
  module DeclDag
    Node = Struct.new(:kind, :name, :requires, :node, :item)

    # `unknown.call(node, kind, name)` is called for a requirement no node declares: it raises, or returns to drop the
    # edge. `cycle.call(node, names)` is called with the names along a cycle (the first is repeated at the end) and raises.
    def self.sort(nodes, unknown:, cycle:)
      by_key = {}
      nodes.each { |n| by_key[[n.kind, n.name]] ||= n }
      done = {}.compare_by_identity
      active = []
      out = []
      visit = lambda do |n|
        next if done[n]

        if (i = active.index { |a| a.equal?(n) })
          cycle.call(n, (active[i..] + [n]).map(&:name))
        end
        active.push(n)
        n.requires.each do |kind, name|
          if (dep = by_key[[kind, name]])
            visit.call(dep)
          else
            unknown.call(n, kind, name)
          end
        end
        active.pop
        done[n] = true
        out << n
      end
      nodes.each { |n| visit.call(n) }
      out
    end
  end
end
