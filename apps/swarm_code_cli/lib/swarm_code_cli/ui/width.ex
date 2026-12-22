defmodule SwarmCodeCLI.UI.Width do
  @moduledoc "Unicode 17.0.0 terminal-cell measurement without grapheme splitting."

  import Bitwise
  alias SwarmCodeCLI.UI.Width.Table

  @default 0x0000
  @line_feed 0x0001
  @emoji_modifier 0x0002
  @regional_indicator 0x0003
  @several_regional_indicator 0x0004
  @emoji_presentation 0x0005
  @zwj_emoji_presentation 0x1006
  @keycap_zwj_emoji_presentation 0x1007
  @regional_indicator_zwj_presentation 0x0009
  @even_regional_indicator_zwj_presentation 0x000A
  @odd_regional_indicator_zwj_presentation 0x000B
  @tag_end_zwj_emoji_presentation 0x0010
  @tag_d1_end_zwj_emoji_presentation 0x0011
  @tag_d2_end_zwj_emoji_presentation 0x0012
  @tag_d3_end_zwj_emoji_presentation 0x0013
  @tag_a1_end_zwj_emoji_presentation 0x0019
  @tag_a2_end_zwj_emoji_presentation 0x001A
  @tag_a3_end_zwj_emoji_presentation 0x001B
  @tag_a4_end_zwj_emoji_presentation 0x001C
  @tag_a5_end_zwj_emoji_presentation 0x001D
  @tag_a6_end_zwj_emoji_presentation 0x001E
  @kirat_rai_vowel_sign_e 0x0020
  @kirat_rai_vowel_sign_ai 0x0021
  @variation_selector_1_2_or_3 0x0200
  @variation_selector_15 0x4000
  @variation_selector_16 0x8000
  @joining_group_alef 0x30FF
  @combining_long_solidus_overlay 0x3CFF
  @solidus_overlay_alef 0x38FF
  @hebrew_letter_lamed 0x3800
  @buginese_letter_ya 0x3801
  @buginese_vowel_sign_i_zwj_letter_ya 0x3C02
  @tifinagh_consonant 0x3803
  @tifinagh_joiner_consonant 0x3C04
  @lisu_tone_letter_mya_na_jeu 0x3C05
  @old_turkic_letter_orkhon_i 0x3806
  @khmer_coeng_eligible_letter 0x3C07
  @ellipsis "…"

  @doc """
  The symbols that frames, bars and columns are drawn with: brackets and their
  rule, box drawing, block elements, the two parallelograms, braille and the
  block sextants. They never join with each other nor with ASCII, and each is
  one cell under the narrow policy. A screen of runs has thousands of them.
  """
  defguard is_drawing(codepoint)
           when codepoint in 0x23A1..0x23AF or codepoint in 0x2500..0x259F or
                  codepoint in 0x25B0..0x25B1 or codepoint in 0x2800..0x28FF or
                  codepoint in 0x1FB00..0x1FB3B

  @spec graphemes(binary()) :: [binary()]
  def graphemes(binary) when is_binary(binary), do: String.graphemes(binary)

  @spec cells(binary(), :narrow | :wide) :: non_neg_integer()
  def cells(binary, ambiguous) when is_binary(binary) and ambiguous in [:narrow, :wide] do
    if printable_ascii?(binary), do: byte_size(binary), else: unicode_cells(binary, ambiguous)
  end

  @doc "True when every byte is printable ASCII (0x20–0x7E): one cell each."
  @spec printable_ascii?(binary()) :: boolean()
  def printable_ascii?(<<c, rest::binary>>) when c in 0x20..0x7E, do: printable_ascii?(rest)
  def printable_ascii?(<<>>), do: true
  def printable_ascii?(_binary), do: false

  defp unicode_cells(<<cp::utf8>>, ambiguous),
    do: elem(width_in_string(cp, @default, ambiguous), 0)

  defp unicode_cells(binary, ambiguous) do
    binary
    |> String.to_charlist()
    |> Enum.reverse()
    |> Enum.reduce({0, @default}, fn cp, {sum, next_info} ->
      {add, info} = width_in_string(cp, next_info, ambiguous)
      {sum + add, info}
    end)
    |> elem(0)
  end

  @doc false
  @spec new_line_state() :: {non_neg_integer(), [binary()], non_neg_integer(), term()}
  def new_line_state, do: {0, [], 0, :none}

  @doc false
  @spec append_grapheme(
          {non_neg_integer(), [binary()], non_neg_integer(), term()},
          binary(),
          :narrow | :wide
        ) ::
          {non_neg_integer(), non_neg_integer(),
           {non_neg_integer(), [binary()], non_neg_integer(), term()}}
  def append_grapheme({cells, _ctx_rev, _ctx_width, :none}, <<c>>, _mode)
      when c in 0x20..0x7E and c not in [?<, ?=, ?>, ?#, ?*] and c not in ?0..?9 do
    occupied = cells + 1
    {occupied, 1, {occupied, [], 0, :none}}
  end

  def append_grapheme({cells, _ctx_rev, _ctx_width, :none}, <<c::utf8>>, :narrow)
      when is_drawing(c) do
    occupied = cells + 1
    {occupied, 1, {occupied, [], 0, :none}}
  end

  def append_grapheme({cells, ctx_rev, ctx_width, state}, grapheme, mode)
      when is_binary(grapheme) and mode in [:narrow, :wide] do
    <<cp::utf8, _::binary>> = grapheme

    if continues?(state, cp, mode) do
      new_ctx_rev = [grapheme | ctx_rev]
      new_ctx_width = new_ctx_rev |> Enum.reverse() |> IO.iodata_to_binary() |> cells(mode)
      occupied = cells - ctx_width + new_ctx_width
      next_state = forward_state(grapheme, state, mode)
      {occupied, cells(grapheme, mode), {occupied, new_ctx_rev, new_ctx_width, next_state}}
    else
      g_width = cells(grapheme, mode)
      occupied = cells + g_width
      next_state = forward_state(grapheme, :none, mode)

      next =
        if next_state == :none,
          do: {occupied, [], 0, :none},
          else: {occupied, [grapheme], g_width, next_state}

      {occupied, g_width, next}
    end
  end

  @doc "Lazy grapheme-aligned units whose contextual cell widths are additive."
  @spec units(binary(), :narrow | :wide) :: Enumerable.t()
  def units(binary, ambiguous) when is_binary(binary) and ambiguous in [:narrow, :wide] do
    Stream.unfold(binary, fn rest ->
      case next_unit(rest, ambiguous) do
        nil -> nil
        {unit, tail} -> {{unit, cells(unit, ambiguous)}, tail}
      end
    end)
  end

  defp next_unit("", _mode), do: nil

  defp next_unit(binary, mode) do
    {first, rest} = String.next_grapheme(binary)
    join_unit(rest, mode, forward_state(first, :none, mode), [first])
  end

  defp join_unit("", _mode, _state, parts),
    do: {parts |> Enum.reverse() |> IO.iodata_to_binary(), ""}

  defp join_unit(rest, mode, state, parts) do
    <<cp::utf8, _::binary>> = rest

    if continues?(state, cp, mode) do
      {grapheme, tail} = String.next_grapheme(rest)
      join_unit(tail, mode, forward_state(grapheme, state, mode), [grapheme | parts])
    else
      {parts |> Enum.reverse() |> IO.iodata_to_binary(), rest}
    end
  end

  defp forward_state("", state, _mode), do: state

  defp forward_state(<<cp::utf8, rest::binary>>, state, mode) do
    next = advance_dependencies(state, cp, mode)
    forward_state(rest, next, mode)
  end

  defp advance_dependencies(:none, cp, mode), do: forward_step(cp, :none, mode)

  defp advance_dependencies(states, cp, mode) when is_list(states) do
    states
    |> Enum.map(&forward_step(cp, &1, mode))
    |> merge_dependencies(forward_step(cp, :none, mode))
  end

  defp advance_dependencies(state, cp, mode) do
    next = forward_step(cp, state, mode)

    if next == state,
      do: merge_dependencies([next], forward_step(cp, :none, mode)),
      else: next
  end

  defp merge_dependencies(states, seed) do
    case Enum.uniq([seed | states]) -- [:none] do
      [] -> :none
      [state] -> state
      states -> states
    end
  end

  defp forward_step(cp, state, mode) do
    next =
      cond do
        state == :lam and Table.transparent_zero_width?(cp) ->
          :lam

        state == :solidus and Table.solidus_transparent?(cp) ->
          :solidus

        state in [:hebrew, :buginese_i, :tifinagh, :turkic] and cp == 0x200D ->
          {:joined, state}

        state in [
          :hebrew,
          :buginese,
          :buginese_i,
          :tifinagh,
          :tifinagh_joiner,
          :turkic,
          :khmer,
          :lisu
        ] and
            Table.ligature_transparent?(cp) ->
          state

        match?({:joined, _}, state) and Table.ligature_transparent?(cp) ->
          state

        state == :buginese and cp == 0x1A17 ->
          :buginese_i

        state in [:tifinagh, {:joined, :tifinagh}] and cp == 0x2D7F ->
          :tifinagh_joiner

        state in [:emoji, :regional] and cp == 0x200D ->
          :emoji_join

        state == :emoji and
            (cp in [0xFE0F, 0x20E3, 0xE007F] or
               emoji_modifier?(cp) or tag_letter?(cp) or tag_digit?(cp)) ->
          :emoji

        state == :kirat and cp == 0x16D67 ->
          :kirat

        regional_indicator?(cp) ->
          :regional

        cp < 0x300 ->
          cond do
            mode == :wide and cp in [?<, ?=, ?>] -> :solidus
            keycap_base?(cp) -> :emoji
            true -> :none
          end

        lam?(cp) ->
          :lam

        cp == 0x5D0 ->
          :hebrew

        cp == 0x1A15 ->
          :buginese

        tifinagh_consonant?(cp) ->
          :tifinagh

        cp == 0x10C32 ->
          :turkic

        cp == 0x17D2 ->
          :khmer

        cp in 0xA4F8..0xA4FB ->
          :lisu

        cp in [0x16D63, 0x16D67, 0x16D68, 0x16D69] ->
          :kirat

        emoji_start?(cp, mode) ->
          :emoji

        true ->
          :none
      end

    next
  end

  # Forward counterparts of width_in_string/match_state's reverse dependencies.
  # Transparent runs stay attached, but an unrelated next scalar is not scanned.
  defp continues?(:none, _cp, _mode), do: false

  defp continues?(states, cp, mode) when is_list(states),
    do: Enum.any?(states, &continues?(&1, cp, mode))

  defp continues?(state, cp, mode) do
    cond do
      state == :lam ->
        Table.transparent_zero_width?(cp) or
          elem(Table.width_info(cp, mode), 1) == @joining_group_alef

      state == :solidus ->
        cp == 0x338 or Table.solidus_transparent?(cp)

      state in [
        :hebrew,
        :buginese,
        :buginese_i,
        :tifinagh,
        :tifinagh_joiner,
        :turkic,
        :khmer,
        :lisu
      ] and
          Table.ligature_transparent?(cp) ->
        true

      match?({:joined, _}, state) and Table.ligature_transparent?(cp) ->
        true

      state == {:joined, :hebrew} ->
        cp == 0x5DC

      state == :buginese ->
        cp == 0x1A17

      state == {:joined, :buginese_i} ->
        cp == 0x1A10

      state in [:tifinagh, {:joined, :tifinagh}] ->
        cp == 0x2D7F or
          (state == {:joined, :tifinagh} and tifinagh_consonant?(cp))

      state == :tifinagh_joiner ->
        tifinagh_consonant?(cp)

      state == {:joined, :turkic} ->
        cp == 0x10C03

      state == :khmer ->
        elem(Table.width_info(cp, mode), 1) == @khmer_coeng_eligible_letter

      state == :lisu ->
        cp in 0xA4FC..0xA4FD

      state == :kirat ->
        cp == 0x16D67

      state == :emoji_join ->
        emoji_start?(cp, mode)

      state == :regional ->
        # String.next_grapheme already pairs RIs; only ZWJ joins the next grapheme.
        cp == 0x200D

      true ->
        false
    end
  end

  defp emoji_start?(cp, mode),
    do:
      regional_indicator?(cp) or emoji_modifier?(cp) or keycap_base?(cp) or
        Table.starts_emoji_presentation_seq?(cp) or
        elem(Table.width_info(cp, mode), 1) == @emoji_presentation

  @spec take_cells(binary(), non_neg_integer(), :narrow | :wide) ::
          {binary(), binary(), non_neg_integer()}
  def take_cells(binary, limit, ambiguous)
      when is_binary(binary) and is_integer(limit) and limit >= 0 and
             ambiguous in [:narrow, :wide] do
    take_prefix(binary, limit, ambiguous, [], 0)
  end

  @spec wrap(binary(), pos_integer(), :narrow | :wide) :: [binary()]
  def wrap(binary, width, ambiguous)
      when is_binary(binary) and is_integer(width) and width > 0 and
             ambiguous in [:narrow, :wide] do
    if binary == "" do
      []
    else
      binary
      |> String.split(["\r\n", "\n"])
      |> Enum.flat_map(fn
        "" -> [""]
        line -> do_wrap(line, width, ambiguous)
      end)
    end
  end

  @spec elide(binary(), non_neg_integer(), :end | :middle, :narrow | :wide) :: binary()
  def elide(binary, limit, position, ambiguous)
      when is_binary(binary) and is_integer(limit) and limit >= 0 and position in [:end, :middle] and
             ambiguous in [:narrow, :wide] do
    if cells(binary, ambiguous) <= limit do
      binary
    else
      ellipsis_width = cells(@ellipsis, ambiguous)

      cond do
        limit < ellipsis_width -> ""
        position == :end -> end_elide(binary, limit - ellipsis_width, ambiguous)
        true -> middle_elide(binary, limit - ellipsis_width, ambiguous)
      end
    end
  end

  defp take_prefix(remaining, limit, ambiguous, prefix, used) do
    case next_unit(remaining, ambiguous) do
      nil ->
        {prefix |> Enum.reverse() |> IO.iodata_to_binary(), "", used}

      {unit, tail} ->
        candidate = [unit | prefix]
        candidate_width = used + cells(unit, ambiguous)

        if candidate_width <= limit,
          do: take_prefix(tail, limit, ambiguous, candidate, candidate_width),
          else: {prefix |> Enum.reverse() |> IO.iodata_to_binary(), remaining, used}
    end
  end

  defp do_wrap(binary, width, ambiguous) do
    {parts, _used, rows} =
      Enum.reduce(units(binary, ambiguous), {[], 0, []}, fn {unit, cells}, {parts, used, rows} ->
        cond do
          used + cells <= width ->
            {[unit | parts], used + cells, rows}

          cells > width ->
            rows = flush_row(parts, rows)
            {[], 0, [unit | rows]}

          true ->
            {[unit], cells, flush_row(parts, rows)}
        end
      end)

    parts |> flush_row(rows) |> Enum.reverse()
  end

  defp flush_row([], rows), do: rows
  defp flush_row(parts, rows), do: [parts |> Enum.reverse() |> IO.iodata_to_binary() | rows]

  defp end_elide(binary, available, ambiguous) do
    {head, _, _} = take_cells(binary, available, ambiguous)
    head <> @ellipsis
  end

  defp middle_elide(binary, available, ambiguous) do
    left_target = div(available, 2)
    {left, _, left_width} = take_cells(binary, left_target, ambiguous)
    right_target = available - left_width

    # Keep the original grapheme boundaries: joining reversed flag sequences
    # and segmenting again can pair different regional indicators.
    right =
      binary
      |> graphemes()
      |> Enum.reverse()
      |> take_suffix(right_target, ambiguous, "")

    candidate = left <> @ellipsis <> right

    if cells(candidate, ambiguous) <= available + cells(@ellipsis, ambiguous),
      do: candidate,
      else: end_elide(binary, available, ambiguous)
  end

  defp take_suffix([], _limit, _ambiguous, suffix), do: suffix

  defp take_suffix([grapheme | rest], limit, ambiguous, suffix) do
    candidate = grapheme <> suffix

    if cells(candidate, ambiguous) <= limit,
      do: take_suffix(rest, limit, ambiguous, candidate),
      else: suffix
  end

  defp width_in_string(cp, next_info, mode) do
    next_info =
      if emoji_presentation?(next_info) and not Table.starts_emoji_presentation_seq?(cp),
        do: unset_emoji_presentation(next_info),
        else: next_info

    cond do
      emoji_presentation?(next_info) and Table.starts_emoji_presentation_seq?(cp) ->
        {if(zwj_emoji_presentation?(next_info), do: 0, else: 2), @emoji_presentation}

      mode == :wide and next_info in [@combining_long_solidus_overlay, @solidus_overlay_alef] and
          cp in [?<, ?=, ?>] ->
        {2, @default}

      cp <= 0xA0 ->
        case cp do
          ?\n -> {1, @line_feed}
          ?\r when next_info == @line_feed -> {0, @default}
          _ -> {1, @default}
        end

      true ->
        width_non_ascii(cp, next_info, mode)
    end
  end

  defp width_non_ascii(cp, next_info, mode) do
    cond do
      next_info != @default and cp == 0xFE0F ->
        {0, set_emoji_presentation(next_info)}

      next_info != @default and variation_1_2_or_3?(cp, mode) ->
        {0, set_vs1_2_3(next_info)}

      next_info != @default and mode == :narrow and cp == 0xFE0E ->
        {0, set_text_presentation(next_info)}

      text_presentation?(next_info) and Table.starts_non_ideographic_text_presentation_seq?(cp) ->
        {1, @default}

      vs1_2_3?(next_info) and cp in [0x2018, 0x2019, 0x201C, 0x201D] ->
        {if(mode == :narrow, do: 2, else: 1), @default}

      ligature_transparent?(next_info) and cp == 0x200D ->
        {0, set_zwj_bit(next_info)}

      ligature_transparent?(next_info) and Table.ligature_transparent?(cp) ->
        {0, next_info}

      true ->
        match_state(cp, clear_unmatched_variation(next_info), mode)
    end
  end

  defp match_state(cp, next_info, mode) do
    cond do
      mode == :wide and next_info == @combining_long_solidus_overlay and
          Table.solidus_transparent?(cp) ->
        {Table.width(cp, mode), @combining_long_solidus_overlay}

      mode == :wide and next_info == @joining_group_alef and cp == 0x338 ->
        {0, @solidus_overlay_alef}

      next_info in [@joining_group_alef, @solidus_overlay_alef] and lam?(cp) ->
        {0, @default}

      next_info == @joining_group_alef and Table.transparent_zero_width?(cp) ->
        {0, @joining_group_alef}

      next_info == set_zwj_bit(@hebrew_letter_lamed) and cp == 0x5D0 ->
        {0, @default}

      next_info == @khmer_coeng_eligible_letter and cp == 0x17D2 ->
        {-1, @default}

      next_info == set_zwj_bit(@buginese_letter_ya) and cp == 0x1A17 ->
        {0, @buginese_vowel_sign_i_zwj_letter_ya}

      next_info == @buginese_vowel_sign_i_zwj_letter_ya and cp == 0x1A15 ->
        {0, @default}

      next_info in [@tifinagh_consonant, set_zwj_bit(@tifinagh_consonant)] and cp == 0x2D7F ->
        {1, @tifinagh_joiner_consonant}

      next_info == set_zwj_bit(@tifinagh_consonant) and tifinagh_consonant?(cp) ->
        {0, @default}

      next_info == @tifinagh_joiner_consonant and tifinagh_consonant?(cp) ->
        {-1, @default}

      next_info == @lisu_tone_letter_mya_na_jeu and cp in 0xA4F8..0xA4FB ->
        {0, @default}

      next_info == set_zwj_bit(@old_turkic_letter_orkhon_i) and cp == 0x10C32 ->
        {0, @default}

      next_info == @emoji_modifier and Table.emoji_modifier_base?(cp) ->
        {0, @emoji_presentation}

      next_info in [@regional_indicator, @several_regional_indicator] and regional_indicator?(cp) ->
        {1, @several_regional_indicator}

      next_info in [
        @emoji_presentation,
        @several_regional_indicator,
        @even_regional_indicator_zwj_presentation,
        @odd_regional_indicator_zwj_presentation,
        @emoji_modifier
      ] and cp == 0x200D ->
        {0, @zwj_emoji_presentation}

      next_info == @zwj_emoji_presentation and cp == 0x20E3 ->
        {0, @keycap_zwj_emoji_presentation}

      next_info == set_emoji_presentation(@zwj_emoji_presentation) and
          Table.starts_emoji_presentation_seq?(cp) ->
        {0, @emoji_presentation}

      next_info == set_emoji_presentation(@keycap_zwj_emoji_presentation) and keycap_base?(cp) ->
        {0, @emoji_presentation}

      next_info == @zwj_emoji_presentation and regional_indicator?(cp) ->
        {1, @regional_indicator_zwj_presentation}

      next_info in [
        @regional_indicator_zwj_presentation,
        @odd_regional_indicator_zwj_presentation
      ] and
          regional_indicator?(cp) ->
        {-1, @even_regional_indicator_zwj_presentation}

      next_info == @even_regional_indicator_zwj_presentation and regional_indicator?(cp) ->
        {3, @odd_regional_indicator_zwj_presentation}

      next_info == @zwj_emoji_presentation and emoji_modifier?(cp) ->
        {0, @emoji_modifier}

      next_info == @zwj_emoji_presentation and cp == 0xE007F ->
        {0, @tag_end_zwj_emoji_presentation}

      next_info == @tag_end_zwj_emoji_presentation and tag_letter?(cp) ->
        {0, @tag_a1_end_zwj_emoji_presentation}

      next_info == @tag_a1_end_zwj_emoji_presentation and tag_letter?(cp) ->
        {0, @tag_a2_end_zwj_emoji_presentation}

      next_info == @tag_a2_end_zwj_emoji_presentation and tag_letter?(cp) ->
        {0, @tag_a3_end_zwj_emoji_presentation}

      next_info == @tag_a3_end_zwj_emoji_presentation and tag_letter?(cp) ->
        {0, @tag_a4_end_zwj_emoji_presentation}

      next_info == @tag_a4_end_zwj_emoji_presentation and tag_letter?(cp) ->
        {0, @tag_a5_end_zwj_emoji_presentation}

      next_info == @tag_a5_end_zwj_emoji_presentation and tag_letter?(cp) ->
        {0, @tag_a6_end_zwj_emoji_presentation}

      next_info in [
        @tag_end_zwj_emoji_presentation,
        @tag_a1_end_zwj_emoji_presentation,
        @tag_a2_end_zwj_emoji_presentation,
        @tag_a3_end_zwj_emoji_presentation,
        @tag_a4_end_zwj_emoji_presentation
      ] and tag_digit?(cp) ->
        {0, @tag_d1_end_zwj_emoji_presentation}

      next_info == @tag_d1_end_zwj_emoji_presentation and tag_digit?(cp) ->
        {0, @tag_d2_end_zwj_emoji_presentation}

      next_info == @tag_d2_end_zwj_emoji_presentation and tag_digit?(cp) ->
        {0, @tag_d3_end_zwj_emoji_presentation}

      next_info in [
        @tag_a3_end_zwj_emoji_presentation,
        @tag_a4_end_zwj_emoji_presentation,
        @tag_a5_end_zwj_emoji_presentation,
        @tag_a6_end_zwj_emoji_presentation,
        @tag_d3_end_zwj_emoji_presentation
      ] and cp == 0x1F3F4 ->
        {0, @emoji_presentation}

      next_info == @zwj_emoji_presentation and
          elem(Table.width_info(cp, mode), 1) == @emoji_presentation ->
        {0, @emoji_presentation}

      next_info == @kirat_rai_vowel_sign_e and cp == 0x16D63 ->
        {0, @default}

      next_info == @kirat_rai_vowel_sign_e and cp == 0x16D67 ->
        {0, @kirat_rai_vowel_sign_ai}

      next_info == @kirat_rai_vowel_sign_e and cp == 0x16D68 ->
        {1, @kirat_rai_vowel_sign_e}

      next_info == @kirat_rai_vowel_sign_e and cp == 0x16D69 ->
        {0, @default}

      next_info == @kirat_rai_vowel_sign_ai and cp == 0x16D63 ->
        {0, @default}

      true ->
        Table.width_info(cp, mode)
    end
  end

  defp clear_unmatched_variation(info) do
    cond do
      text_presentation?(info) -> unset_text_presentation(info)
      vs1_2_3?(info) -> unset_vs1_2_3(info)
      true -> info
    end
  end

  defp emoji_presentation?(info), do: (info &&& @variation_selector_16) == @variation_selector_16
  defp zwj_emoji_presentation?(info), do: (info &&& 0xB000) == 0x9000
  defp text_presentation?(info), do: (info &&& @variation_selector_15) == @variation_selector_15
  defp vs1_2_3?(info), do: (info &&& @variation_selector_1_2_or_3) == @variation_selector_1_2_or_3
  defp ligature_transparent?(info), do: (info &&& 0x0800) == 0x0800
  defp set_zwj_bit(info), do: info ||| 0x0400

  defp set_emoji_presentation(info) do
    if (info &&& 0x2000) == 0x2000 or (info &&& 0x9000) == 0x1000,
      do:
        (info ||| @variation_selector_16) &&&
          bnot(@variation_selector_15 ||| @variation_selector_1_2_or_3),
      else: @variation_selector_16
  end

  defp unset_emoji_presentation(info) do
    if (info &&& 0x2000) == 0x2000, do: info &&& bnot(@variation_selector_16), else: @default
  end

  defp set_text_presentation(info) do
    if (info &&& 0x2000) == 0x2000,
      do:
        (info ||| @variation_selector_15) &&&
          bnot(@variation_selector_16 ||| @variation_selector_1_2_or_3),
      else: @variation_selector_15
  end

  defp unset_text_presentation(info), do: info &&& bnot(@variation_selector_15)

  defp set_vs1_2_3(info) do
    if (info &&& 0x2000) == 0x2000,
      do:
        (info ||| @variation_selector_1_2_or_3) &&&
          bnot(@variation_selector_15 ||| @variation_selector_16),
      else: @variation_selector_1_2_or_3
  end

  defp unset_vs1_2_3(info), do: info &&& bnot(@variation_selector_1_2_or_3)
  defp variation_1_2_or_3?(cp, :narrow), do: cp == 0xFE01
  defp variation_1_2_or_3?(cp, :wide), do: cp in [0xFE00, 0xFE02]
  defp regional_indicator?(cp), do: cp in 0x1F1E6..0x1F1FF
  defp emoji_modifier?(cp), do: cp in 0x1F3FB..0x1F3FF
  defp keycap_base?(cp), do: cp in ?0..?9 or cp in [?#, ?*]
  defp tag_letter?(cp), do: cp in 0xE0061..0xE007A
  defp tag_digit?(cp), do: cp in 0xE0030..0xE0039

  defp lam?(cp),
    do: cp == 0x644 or cp in 0x6B5..0x6B8 or cp in [0x76A, 0x8A6, 0x8C7]

  defp tifinagh_consonant?(cp), do: cp in 0x2D31..0x2D65 or cp == 0x2D6F
end
