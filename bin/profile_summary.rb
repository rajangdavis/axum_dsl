#!/usr/bin/env ruby
# frozen_string_literal: true

# Turns the span lines of a service built with `set :profile, true` (or AXUM_DSL_PROFILE=1) into a table per route.
#
#   ruby profile_summary.rb LOG [LOG ...]       a server's stdout; lines that are not span lines are skipped
#
# Each closed span is one JSON line (tracing-subscriber, FmtSpan::CLOSE): its name and fields, the chain of its
# ancestors, and time.busy + time.idle, its length. A request is the `request` root and everything under it
# (docs/cli.md, "Profiling"). For each route (the DSL route the request reached) the table lists every phase of the
# tree: how many times per request it ran, the p50 and p95 of the time a request spent in it (summed over its runs,
# so a partial that ran 40 times is one number), and its share of the request, both whole (`total`, children
# included) and `self` (children taken out, so the self column adds up to 100% down the tree).
require "json"

UNITS = { "ns" => 1e-6, "µs" => 1e-3, "us" => 1e-3, "ms" => 1.0, "s" => 1000.0 }.freeze

# "1.23ms" => milliseconds
def millis(text)
  m = /\A([\d.]+)(ns|µs|us|ms|s)\z/.match(text.to_s) or return 0.0
  m[1].to_f * UNITS.fetch(m[2])
end

# The detail that tells two spans of one name apart.
def label(span)
  detail = span["stmt"] || span["template"] || span["route"] || span["kind"]
  detail ? "#{span['name']} #{detail}" : span["name"].to_s
end

def pct(values, q)
  return 0.0 if values.empty?

  sorted = values.sort
  sorted[[(q * (sorted.size - 1)).round, sorted.size - 1].min]
end

routes = Hash.new { |h, k| h[k] = { requests: [] } }
open_requests = Hash.new { |h, k| h[k] = [] }
skipped = 0
sample = nil

ARGV.each do |file|
  File.foreach(file, encoding: "UTF-8") do |line|
    next unless line.start_with?("{") && line.include?("\"close\"")

    ev = JSON.parse(line) rescue next
    span = ev["span"]
    chain = ev["spans"]
    next unless span && chain && ev.dig("fields", "message") == "close"

    chain = chain.reverse if chain.size > 1 && chain.last["name"] == "request" && chain.first["name"] != "request" # leaf first
    # tracing-subscriber 0.3.23 FmtSpan::CLOSE emits ancestors only in `spans`, so append `span` when missing.
    chain = chain + [span] unless chain.last == span
    root = chain.first
    unless root && root["name"] == "request"
      sample ||= line[0, 700]
      next skipped += 1
    end

    ms = millis(ev.dig("fields", "time.busy")) + millis(ev.dig("fields", "time.idle"))
    req = root["req"]
    path = chain.map { |s| label(s) }
    if span["name"] == "request"
      events = open_requests.delete(req) || []
      route = events.find { |e| e[:path].size == 2 && e[:path].last.start_with?("route ") }
      key = route ? route[:path].last.delete_prefix("route ") : "(no route: #{span['method']} #{span['path'].to_s.split('/')[0, 2].join('/')})"
      routes[key][:requests] << { total: ms, events: events }
    else
      open_requests[req] << { path: path, ms: ms }
    end
  end
end

puts "a span line that belongs to no request, for a look at its shape:\n#{sample}" if sample && routes.empty?
puts "profile: #{routes.values.sum { |r| r[:requests].size }} requests, #{routes.size} routes#{skipped.zero? ? '' : " (#{skipped} spans of no request skipped)"}"
routes.sort_by { |_, r| -r[:requests].size }.each do |key, data|
  reqs = data[:requests]
  n = reqs.size
  next if n < 5 && key.start_with?("(no route")

  totals = reqs.map { |r| r[:total] }
  mean_total = totals.sum / n
  # per request: sum of span length by phase path; self = that minus the sum of its direct children's
  per_req = reqs.map do |r|
    sums = Hash.new(0.0)
    counts = Hash.new(0)
    r[:events].each do |e|
      sums[e[:path]] += e[:ms]
      counts[e[:path]] += 1
    end
    [sums, counts]
  end
  paths = per_req.flat_map { |sums, _| sums.keys }.uniq
  # every ancestor path is a row, in tree order, even one no span of its own closed under (it has no time of its own)
  rows = paths.sort_by { |p| p.map { |l| l } }
  puts
  puts format("%s   %d requests, request p50 %.2f ms, p95 %.2f ms, mean %.2f ms", key, n, pct(totals, 0.5), pct(totals, 0.95), mean_total)
  puts format("  %-58s %7s %9s %9s %8s %8s", "phase", "n/req", "p50 ms", "p95 ms", "total %", "self %")
  puts format("  %-58s %7s %9.3f %9.3f %8.1f %8s", "request", "1", pct(totals, 0.5), pct(totals, 0.95), 100.0, "")
  rows.each do |path|
    mine = per_req.map { |sums, _| sums[path] }
    cnt = per_req.sum { |_, counts| counts[path] }.to_f / n
    kids = rows.select { |p| p.size == path.size + 1 && p[0, path.size] == path }
    child_ms = per_req.map { |sums, _| kids.sum { |k| sums[k] } }
    self_ms = mine.zip(child_ms).map { |a, b| [a - b, 0.0].max }
    depth = path.size - 1
    name = "#{'  ' * [depth - 1, 0].max}#{path.last}"
    puts format("  %-58s %7.1f %9.3f %9.3f %8.1f %8.1f", name[0, 58], cnt, pct(mine, 0.5), pct(mine, 0.95), 100.0 * mine.sum / n / mean_total, 100.0 * self_ms.sum / n / mean_total)
  end
  req_children = rows.select { |p| p.size == 2 }
  rest = per_req.each_with_index.map { |(sums, _), i| [totals[i] - req_children.sum { |k| sums[k] }, 0.0].max }
  puts format("  %-58s %7s %9.3f %9.3f %8s %8.1f", "(request self: middleware, filters, extractors)", "", pct(rest, 0.5), pct(rest, 0.95), "", 100.0 * rest.sum / n / mean_total)
end
