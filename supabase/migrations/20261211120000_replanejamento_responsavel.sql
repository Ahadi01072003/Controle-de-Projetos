-- v7: o responsável pode replanejar as atividades e etapas em que é o responsável.
-- Regras para quem não é gestor:
--   * mudar o plano exige registrar exatamente um replanejamento novo (com motivo e justificativa),
--     sem mexer nos replanejamentos anteriores;
--   * correção de cadastro continua só com o gestor;
--   * a etapa precisa caber dentro das datas da atividade.
-- Em todo replanejamento ou correção novos, o banco grava quem fez (por / porNome) e,
-- para o responsável, a data e hora do servidor (em).

-- confere um replanejamento feito por quem não é gestor (o = antes, n = depois)
create or replace function public._chk_replan(o jsonb, n jsonb, oque text) returns void
language plpgsql immutable set search_path = '' as $$
declare orp jsonb; nrp jsonb; r jsonb; j int;
begin
  if (o->>'iniOrig') is distinct from (n->>'iniOrig') and not (nullif(o->>'iniOrig', '') is null and n->>'iniOrig' = o->>'iniPlan') then
    raise exception 'O plano original da % só um gestor altera.', oque; end if;
  if (o->>'fimOrig') is distinct from (n->>'fimOrig') and not (nullif(o->>'fimOrig', '') is null and n->>'fimOrig' = o->>'fimPlan') then
    raise exception 'O plano original da % só um gestor altera.', oque; end if;
  orp := coalesce(o->'replans', '[]'::jsonb); nrp := coalesce(n->'replans', '[]'::jsonb);
  if jsonb_typeof(orp) <> 'array' then orp := '[]'::jsonb; end if;
  if jsonb_typeof(nrp) <> 'array' then raise exception 'Histórico de replanejamentos inválido.'; end if;
  if (o->>'iniPlan') is not distinct from (n->>'iniPlan') and (o->>'fimPlan') is not distinct from (n->>'fimPlan') then
    if orp is distinct from nrp then raise exception 'O histórico de replanejamentos não pode ser alterado.'; end if;
    return;
  end if;
  if coalesce(n->>'iniPlan', '') = '' or coalesce(n->>'fimPlan', '') = '' then
    raise exception 'Informe o início e o fim planejados.'; end if;
  if (n->>'fimPlan') < (n->>'iniPlan') then
    raise exception 'O fim planejado não pode ser antes do início planejado.'; end if;
  if jsonb_array_length(nrp) <> jsonb_array_length(orp) + 1 then
    raise exception 'Mudar as datas planejadas exige registrar o replanejamento (motivo e justificativa).'; end if;
  for j in 0 .. jsonb_array_length(orp) - 1 loop
    if (nrp->j) is distinct from (orp->j) then raise exception 'Os replanejamentos anteriores não podem ser alterados.'; end if;
  end loop;
  r := nrp->(jsonb_array_length(nrp) - 1);
  if (r->>'iniDe') is distinct from (o->>'iniPlan') or (r->>'iniPara') is distinct from (n->>'iniPlan')
     or (r->>'fimDe') is distinct from (o->>'fimPlan') or (r->>'fimPara') is distinct from (n->>'fimPlan') then
    raise exception 'O registro do replanejamento não confere com as datas.'; end if;
  if coalesce(r->>'motivo', '') = '' then raise exception 'Escolha o motivo do replanejamento.'; end if;
  if length(trim(coalesce(r->>'comentario', ''))) < 5 then raise exception 'Escreva uma justificativa (pelo menos 5 caracteres).'; end if;
end $$;
revoke execute on function public._chk_replan(jsonb, jsonb, text) from public, anon;
grant execute on function public._chk_replan(jsonb, jsonb, text) to authenticated;

-- carimba quem fez (e, se pedido, quando) nos itens novos de replans / correcoes
create or replace function public._carimbo(o jsonb, n jsonb, forca boolean, uid text, nome text) returns jsonb
language plpgsql stable set search_path = '' as $$
declare k text; arr jsonb; it jsonb; j int; ol int;
begin
  foreach k in array array['replans', 'correcoes'] loop
    arr := n->k;
    if coalesce(jsonb_typeof(arr), '') <> 'array' then continue; end if;
    ol := case when jsonb_typeof(o->k) = 'array' then jsonb_array_length(o->k) else 0 end;
    if jsonb_array_length(arr) <= ol then continue; end if;
    for j in ol .. jsonb_array_length(arr) - 1 loop
      it := arr->j;
      if jsonb_typeof(it) <> 'object' then continue; end if;
      if forca then
        it := it || jsonb_build_object('por', uid, 'porNome', coalesce(nome, ''), 'em', to_jsonb(now()));
      else
        if coalesce(it->>'por', '') = '' then it := it || jsonb_build_object('por', uid); end if;
        if coalesce(it->>'porNome', '') = '' and (it->>'por') = uid then it := it || jsonb_build_object('porNome', coalesce(nome, '')); end if;
      end if;
      arr := jsonb_set(arr, array[j::text], it);
    end loop;
    n := jsonb_set(n, array[k], arr);
  end loop;
  return n;
end $$;
revoke execute on function public._carimbo(jsonb, jsonb, boolean, text, text) from public, anon;
grant execute on function public._carimbo(jsonb, jsonb, boolean, text, text) to authenticated;

create or replace function public.docs_before() returns trigger language plpgsql security invoker set search_path = '' as $$
declare
  me text; oldd jsonb; newd jsonb; k text; i int; e jsonb; oe jsonb; actmine boolean; gest boolean;
  uid text; meunome text; ets jsonb; oets jsonb;
  allowed_act text[] := array['iniReal','fimReal','progresso','diario','notas','obs','atualizadoEm','iniAuto','fimAuto','etapas',
                              'iniPlan','fimPlan','replans','iniOrig','fimOrig'];
  exec_act text[] := array['iniReal','fimReal','progresso','diario','notas','obs','iniAuto','fimAuto'];
  plan_keys text[] := array['iniPlan','fimPlan','replans','iniOrig','fimOrig'];
  allowed_sub text[] := array['iniReal','fimReal','progresso','diario','notas','iniPlan','fimPlan','replans','iniOrig','fimOrig'];
begin
  new.project_id := case new.coll
    when 'metas' then new.id
    when 'atividades' then nullif(new.data->>'metaId','')
    when 'eventos' then nullif(new.data->>'metaId','')
    when 'reunioes' then nullif(new.data->>'projetoId','')
    else null end;
  new.updated_at := now();
  new.updated_by := auth.uid();
  if tg_op = 'INSERT' then new.version := 1; else new.version := old.version + 1; end if;

  if new.coll = 'eventos' and tg_op = 'INSERT' and auth.uid() is not null then
    new.data := jsonb_set(new.data, '{por}', to_jsonb(auth.uid()::text));
  end if;

  if new.coll <> 'atividades' or tg_op <> 'UPDATE' or auth.uid() is null then return new; end if;

  uid := auth.uid()::text;
  gest := public.is_admin() or coalesce(public.my_level(old.project_id), '') = 'gestor';

  -- responsável: execução e replanejamento só do que é dele
  if not gest then
    me := public.my_pessoa();
    if me is null then raise exception 'Seu usuário não está ligado a um responsável.'; end if;
    oldd := old.data; newd := new.data; actmine := (oldd->>'respId') = me;
    for k in select key from jsonb_each(newd) loop
      if (oldd->k) is distinct from (newd->k) and not (k = any(allowed_act)) then
        raise exception 'O campo "%" só pode ser alterado por um gestor do projeto.', k; end if;
    end loop;
    for k in select key from jsonb_each(oldd) loop
      if not (newd ? k) and not (k = any(allowed_act)) then
        raise exception 'O campo "%" só pode ser alterado por um gestor do projeto.', k; end if;
    end loop;
    if not actmine then
      foreach k in array exec_act loop
        if (oldd->k) is distinct from (newd->k) then
          if k in ('progresso','diario','notas','obs') or (oldd->'etapas') is not distinct from (newd->'etapas') then
            raise exception 'Você só pode lançar nas atividades e etapas em que é o responsável.'; end if;
        end if;
      end loop;
      foreach k in array plan_keys loop
        if (oldd->k) is distinct from (newd->k) then
          raise exception 'Só o responsável pela atividade ou um gestor pode replanejá-la.'; end if;
      end loop;
    else
      perform public._chk_replan(oldd, newd, 'atividade');
    end if;
    if (oldd->'etapas') is distinct from (newd->'etapas') then
      if jsonb_array_length(coalesce(oldd->'etapas','[]'::jsonb)) <> jsonb_array_length(coalesce(newd->'etapas','[]'::jsonb)) then
        raise exception 'Criar ou excluir etapas só um gestor do projeto.'; end if;
      for i in 0 .. jsonb_array_length(coalesce(newd->'etapas','[]'::jsonb)) - 1 loop
        e := newd->'etapas'->i; oe := oldd->'etapas'->i;
        if (e->>'id') is distinct from (oe->>'id') then raise exception 'A ordem das etapas só um gestor altera.'; end if;
        if e is distinct from oe then
          if coalesce(nullif(oe->>'respId',''), oldd->>'respId') is distinct from me then
            raise exception 'Esta etapa é de outro responsável.'; end if;
          for k in select key from jsonb_each(e) union select key from jsonb_each(oe) loop
            if (e->k) is distinct from (oe->k) and not (k = any(allowed_sub)) then
              raise exception 'O campo "%" da etapa só um gestor altera.', k; end if;
          end loop;
          perform public._chk_replan(oe, e, 'etapa');
          if ((e->>'iniPlan') is distinct from (oe->>'iniPlan') or (e->>'fimPlan') is distinct from (oe->>'fimPlan'))
             and ((e->>'iniPlan') < (newd->>'iniPlan') or (e->>'fimPlan') > (newd->>'fimPlan')) then
            raise exception 'A etapa precisa caber dentro das datas da atividade.'; end if;
        end if;
      end loop;
    end if;
  end if;

  -- histórico: quem replanejou / corrigiu (para o responsável, também a hora do servidor)
  select p.nome into meunome from public.profiles p where p.id = auth.uid();
  new.data := public._carimbo(old.data, new.data, not gest, uid, meunome);
  ets := new.data->'etapas'; oets := old.data->'etapas';
  if jsonb_typeof(ets) = 'array' then
    for i in 0 .. jsonb_array_length(ets) - 1 loop
      e := ets->i;
      if coalesce(jsonb_typeof(e), '') <> 'object' then continue; end if;
      select x into oe from jsonb_array_elements(case when jsonb_typeof(oets) = 'array' then oets else '[]'::jsonb end) x
        where x->>'id' = e->>'id' limit 1;
      if not found then oe := '{}'::jsonb; end if;
      ets := jsonb_set(ets, array[i::text], public._carimbo(coalesce(oe, '{}'::jsonb), e, not gest, uid, meunome));
    end loop;
    new.data := jsonb_set(new.data, '{etapas}', ets);
  end if;
  return new;
end $$;
