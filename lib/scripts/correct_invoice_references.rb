# frozen_string_literal: true

#  Copyright (c) 2026, Die Mitte Schweiz. This file is part of
#  hitobito_die_mitte and licensed under the Affero General Public License version 3
#  or later. See the COPYING file at the top-level directory or at
#  https://github.com/hitobito/hitobito_die_mitte.

# Overwrites reference and esr_number of the invoices of an invoice run with the values of a
# csv exported by Export::Tabular::Messages::LettersWithInvoice.
#
#   [DRY_RUN=1] bin/rails runner lib/scripts/correct_invoice_references.rb \
#     INVOICE_RUN_ID LETTERS.csv [SUMMARY.csv]

require "csv"

class CorrectInvoiceReferences
  UPDATE_BATCH_SIZE = 5_000

  SUMMARY_HEADERS = %w[csv_line person first_name last_name company_name zip_code town
    invoice_id status match csv_reference csv_esr_number
    reference_before reference_after esr_number_before esr_number_after note].freeze

  Entry = Struct.new(:line, :person, :first_name, :last_name, :company_name, :zip_code, :town,
    :recipient_address, :reference, :esr_number, keyword_init: true) do
    def summary_values
      [line, person, first_name, last_name, company_name, zip_code, town]
    end
  end

  Result = Struct.new(:entry, :invoice, :status, :match, :before, :after, :note,
    keyword_init: true) do
    def to_csv_row
      entry.summary_values +
        [invoice&.id, status, match, entry.reference, entry.esr_number] +
        change_values + [note]
    end

    def change_values
      return Array.new(4) unless invoice

      [before[:reference], after[:reference], before[:esr_number], after[:esr_number]]
    end
  end

  class CsvReader
    INVOICE_ATTRS = %i[esr_number reference recipient_address].freeze
    PERSON_ATTRS = %i[first_name last_name company_name zip_code town].freeze
    HOUSEMATE_ATTRS = %i[first_name last_name reference].freeze
    MAX_HOUSEHOLD_SIZE = 50

    def initialize(path)
      @path = path
    end

    def entries
      csv.each.with_index(2).flat_map do |row, line|
        household_entries(row.to_h.transform_keys { |label| columns[label] }, line)
      end
    end

    private

    attr_reader :path

    def household_entries(row, line)
      main = Entry.new(line: line, person: 1, **row.slice(*Entry.members))
      housemates = (2..household_size).map { |index| housemate_entry(row, line, index, main) }
      [main, *housemates].select { |entry| entry.reference.present? }
    end

    def housemate_entry(row, line, index, main)
      attrs = HOUSEMATE_ATTRS.index_with { |attr| row[housemate_column(attr, index)] }
      Entry.new(line: line, person: index, zip_code: main.zip_code, town: main.town,
        esr_number: esr_number_for(attrs[:reference]), **attrs)
    end

    # Housemates are exported without esr_number. SCOR references (RF...) do not contain it.
    def esr_number_for(reference)
      return if reference.blank? || reference.start_with?(Invoice::ScorReference::PREFIX)

      Invoice::PaymentSlip.format_as_esr(reference)
    end

    def household_size
      @household_size ||= (2..MAX_HOUSEHOLD_SIZE)
        .take_while { |index| column?(housemate_column(:reference, index)) }
        .last || 1
    end

    def column?(attr)
      csv.headers.include?(columns.key(attr))
    end

    def csv
      @csv ||= CSV.parse(content, headers: true, col_sep: Settings.csv.separator.strip)
    end

    def content
      utf8 = File.read(path, encoding: "bom|utf-8")
      utf8.valid_encoding? ? utf8 : File.read(path, encoding: "iso-8859-1:utf-8")
    end

    # Maps the localized csv headers to attribute keys
    def columns
      @columns ||= I18n.available_locales.lazy.map { |locale| labels(locale) }.find do |labels|
        labels.values_at(*csv.headers).compact.to_set.superset?(Set[:reference, :esr_number])
      end || raise("Could not detect the language of the csv headers: #{csv.headers.join(", ")}")
    end

    def labels(locale)
      I18n.with_locale(locale) do
        invoice = INVOICE_ATTRS.index_by { |attr| Invoice.human_attribute_name(attr) }
        person = PERSON_ATTRS.index_by { |attr| Person.human_attribute_name(attr) }
        housemates = (2..MAX_HOUSEHOLD_SIZE).to_a.product(HOUSEMATE_ATTRS)
          .to_h { |index, attr| [housemate_label(attr, index), housemate_column(attr, index)] }
        invoice.merge(person).merge(housemates).transform_keys(&:to_s)
      end
    end

    def housemate_label(attr, index)
      I18n.t("export.tabular.messages.letters_with_invoice.housemate_n_attr",
        index: index,
        attr: Person.human_attribute_name(attr, default: Invoice.human_attribute_name(attr)))
    end

    def housemate_column(attr, index)
      :"#{attr}_#{index}"
    end
  end

  # Finds each invoice at most once, trying the strategies in order until one is unique.
  class Matcher
    STRATEGIES = %i[recipient_address person invoice_recipient].freeze
    FAILURES = %i[ambiguous duplicate not_found].freeze

    def initialize(invoices)
      @invoices = invoices
      @claimed = Set.new
      @indexes = {}
    end

    # Returns [invoice, strategy] or [nil, failure].
    def find(entry)
      failures = STRATEGIES.map do |strategy|
        candidates = candidates(strategy, entry)
        unclaimed = candidates.reject { |invoice| @claimed.include?(invoice) }
        return claim(unclaimed.first, strategy) if unclaimed.one?

        failure(candidates, unclaimed)
      end
      [nil, failures.min_by { |failure| FAILURES.index(failure) }]
    end

    private

    def claim(invoice, strategy)
      @claimed << invoice
      [invoice, strategy]
    end

    def failure(candidates, unclaimed)
      if unclaimed.many?
        :ambiguous
      elsif candidates.any?
        :duplicate
      else
        :not_found
      end
    end

    def candidates(strategy, entry)
      key = entry_key(strategy, entry)
      key ? index(strategy).fetch(key, []) : []
    end

    def index(strategy)
      @indexes[strategy] ||= @invoices
        .group_by { |invoice| invoice_key(strategy, invoice) }
        .except(nil)
    end

    def entry_key(strategy, entry)
      case strategy
      when :recipient_address then address_key(entry.recipient_address)
      when :person then person_key(entry)
      when :invoice_recipient then name_key(entry.first_name, entry.last_name, entry.zip_code)
      end
    end

    def invoice_key(strategy, invoice)
      case strategy
      when :recipient_address then address_key(recipient_address(invoice))
      when :person then person_key(invoice.recipient) if invoice.recipient.is_a?(Person)
      when :invoice_recipient
        name_key(invoice.recipient_first_name, invoice.recipient_last_name,
          invoice.recipient_zip_code)
      end
    end

    def recipient_address(invoice)
      if invoice.recipient_address_values.empty?
        invoice.deprecated_recipient_address
      else
        invoice.recipient_address_values.join("\n")
      end
    end

    def address_key(address)
      normalize(address).presence
    end

    def person_key(person)
      name_key(person.first_name, person.last_name, person.zip_code, person.company_name)
    end

    def name_key(first_name, last_name, zip_code, company_name = nil)
      key = [first_name, last_name, zip_code, company_name].map { |value| normalize(value) }
      key unless [first_name, last_name, company_name].all?(&:blank?)
    end

    def normalize(value)
      value.to_s.unicode_normalize(:nfkc).squish.downcase
    end
  end

  attr_reader :invoice_run, :csv_path, :summary_path, :dry_run, :output

  def initialize(invoice_run_id:, csv_path:, summary_path: nil, dry_run: false,
    output: $stdout)
    @invoice_run = InvoiceRun.find(invoice_run_id)
    @csv_path = Pathname.new(csv_path)
    @summary_path = Pathname.new(summary_path || default_summary_path)
    @dry_run = dry_run
    @output = output
  end

  def run
    results = entries.map { |entry| process(entry) }
    Invoice.transaction(requires_new: true) do
      update_invoices(results.select { |result| result.status == :changed })
      rollback_if_duplicates(results)
      raise ActiveRecord::Rollback if dry_run
    end

    write_summary(results)
    print_statistics(results)
    results
  end

  private

  def entries
    @entries ||= CsvReader.new(csv_path).entries
  end

  def matcher
    @matcher ||= Matcher.new(invoice_run.invoices.includes(:recipient).to_a)
  end

  def process(entry)
    invoice, match = matcher.find(entry)
    return Result.new(entry: entry, status: match) unless invoice

    before = invoice.slice(:reference, :esr_number).symbolize_keys
    after = {reference: entry.reference, esr_number: entry.esr_number || before[:esr_number]}
    Result.new(entry: entry, invoice: invoice, match: match, before: before,
      after: after, status: apply(before, after),
      note: ("esr_number not derivable from csv, kept" unless entry.esr_number))
  end

  def apply(before, after)
    return :unchanged if before == after
    if conflicting_references.include?(after[:reference]) ||
        conflicting_esr_numbers.include?(after[:esr_number])
      return :conflict
    end

    :changed
  end

  def update_invoices(results)
    results.each_slice(UPDATE_BATCH_SIZE) do |batch|
      Invoice.connection.exec_update(update_sql(batch))
    end
  end

  def update_sql(batch)
    connection = Invoice.connection
    values = batch.map do |result|
      row = [result.invoice.id, *result.after.values_at(:reference, :esr_number)]
      "(#{row.map { |value| connection.quote(value) }.join(", ")})"
    end
    <<~SQL
      UPDATE invoices
      SET reference = changes.reference, esr_number = changes.esr_number,
        updated_at = #{connection.quote(Time.current)}
      FROM (VALUES #{values.join(", ")}) AS changes(id, reference, esr_number)
      WHERE invoices.id = changes.id
    SQL
  end

  def conflicting_references
    @conflicting_references ||= foreign_invoices.where(reference: entries.map(&:reference))
      .pluck(:reference).to_set
  end

  def conflicting_esr_numbers
    @conflicting_esr_numbers ||= foreign_invoices
      .where(esr_number: entries.map(&:esr_number).compact)
      .pluck(:esr_number).to_set
  end

  def foreign_invoices
    Invoice.where.not(id: invoice_run.invoices.select(:id))
  end

  def rollback_if_duplicates(results)
    changed = results.select { |result| result.status == :changed }
    duplicates = %i[reference esr_number].flat_map { |column| duplicates(changed, column) }
    return if duplicates.empty?

    output.puts "ABORTED, values used by more than one invoice: " \
      "#{duplicates.join(", ")}. Nothing was changed."
    changed.each { |result| result.status = :rolled_back }
    raise ActiveRecord::Rollback
  end

  def duplicates(changed, column)
    values = changed.map { |result|
      result.after[column] if result.after[column] != result.before[column]
    }
    Invoice.where(column => values.compact).group(column).having("COUNT(*) > 1").count.keys
  end

  def write_summary(results)
    CSV.open(summary_path, "w") do |summary|
      summary << SUMMARY_HEADERS
      results.each { |result| summary << result.to_csv_row }
    end
  end

  def print_statistics(results)
    output.puts "DRY RUN, nothing was changed." if dry_run
    results.group_by(&:status).each { |status, list| output.puts "#{status}: #{list.size}" }
    output.puts "Summary written to #{summary_path}"
  end

  def default_summary_path
    csv_path.sub_ext(".summary-#{Time.current.strftime("%Y%m%d%H%M%S")}.csv")
  end
end

if File.expand_path($PROGRAM_NAME) == File.expand_path(__FILE__)
  invoice_run_id, csv_path, summary_path = ARGV
  unless invoice_run_id && csv_path
    abort "Usage: [DRY_RUN=1] bin/rails runner #{__FILE__} INVOICE_RUN_ID CSV [SUMMARY_CSV]"
  end

  CorrectInvoiceReferences.new(
    invoice_run_id: invoice_run_id, csv_path: csv_path, summary_path: summary_path,
    dry_run: ActiveModel::Type::Boolean.new.cast(ENV["DRY_RUN"]) || false # rubocop:disable Rails/EnvironmentVariableAccess
  ).run
end
