// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//  Registrable domain (eTLD+1) from a trimmed Mozilla Public Suffix List.
//  Data: https://publicsuffix.org/list/public_suffix_list.dat (MPL-2.0).
//  Fallback when no rule matches: last two labels (or the whole host).
//

import Foundation

nonisolated enum PublicSuffix {
    static func registrableDomain(for url: URL) -> String {
        registrableDomain(host: url.host() ?? url.host ?? "")
    }

    static func registrableDomain(host raw: String) -> String {
        var host = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.hasPrefix("["), host.hasSuffix("]") {
            host.removeFirst()
            host.removeLast()
        }
        if host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty else { return "" }
        if isIP(host) { return host }

        let labels = host.split(separator: ".", omittingEmptySubsequences: true).map(String.init)
        guard labels.count > 1 else { return host }

        for index in 0..<labels.count {
            let candidate = labels[index...].joined(separator: ".")
            if suffixes.contains(candidate) {
                if index == 0 { return host }
                return labels[(index - 1)...].joined(separator: ".")
            }
        }
        return labels.suffix(2).joined(separator: ".")
    }

    static func cookie(_ cookie: HTTPCookie, belongsTo host: String) -> Bool {
        let raw = cookie.domain.hasPrefix(".") ? String(cookie.domain.dropFirst()) : cookie.domain
        let cookieHost = raw.lowercased()
        let site = host.lowercased()
        let cookieReg = registrableDomain(host: cookieHost)
        let siteReg = registrableDomain(host: site)
        if !cookieReg.isEmpty, !siteReg.isEmpty {
            return cookieReg == siteReg
        }
        return cookieHost == site || site.hasSuffix("." + cookieHost) || cookieHost.hasSuffix("." + site)
    }

    private static func isIP(_ host: String) -> Bool {
        if host.contains(":") { return true }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        return parts.allSatisfy { part in
            guard let value = Int(part) else { return false }
            return (0...255).contains(value)
        }
    }

    /// Trimmed PSL: all ccTLDs, common gTLDs, and the multi-label suffixes
    /// that would otherwise collapse `news.example.co.uk` to `co.uk`.
    private static let suffixes: Set<String> = {
        var set = Set<String>()
        set.formUnion(Self.ccTLDs.split(separator: " ").map(String.init))
        set.formUnion(Self.gTLDs.split(separator: " ").map(String.init))
        set.formUnion(Self.multi.split(separator: " ").map(String.init))
        return set
    }()

    private static let ccTLDs = """
    ad ae af ag ai al am ao aq ar as at au aw ax az ba bb bd be bf bg bh bi bj \
    bl bm bn bo bq br bs bt bv bw by bz ca cc cd cf cg ch ci ck cl cm cn co cr \
    cu cv cw cx cy cz de dj dk dm do dz ec ee eg eh er es et eu fi fj fk fm fo \
    fr ga gb gd ge gf gg gh gi gl gm gn gp gq gr gs gt gu gw gy hk hm hn hr ht \
    hu id ie il im in io iq ir is it je jm jo jp ke kg kh ki km kn kp kr kw ky \
    kz la lb lc li lk lr ls lt lu lv ly ma mc md me mg mh mk ml mm mn mo mp mq \
    mr ms mt mu mv mw mx my mz na nc ne nf ng ni nl no np nr nu nz om pa pe pf \
    pg ph pk pl pm pn pr ps pt pw py qa re ro rs ru rw sa sb sc sd se sg sh si \
    sj sk sl sm sn so sr ss st su sv sx sy sz tc td tf tg th tj tk tl tm tn to \
    tr tt tv tw tz ua ug uk um us uy uz va vc ve vg vi vn vu wf ws ye yt za zm zw
    """

    private static let gTLDs = """
    com org net edu gov mil int info biz name pro aero coop museum xxx xyz \
    online site shop app dev io ai co me tv cc ws fm ly to gg gd so vc bz top \
    club vip icu work click link live news blog cloud tech store space website \
    fun today world digital email group company solutions systems network \
    support services studio design media video audio music photo pics art game \
    games play run page host rest cafe bar pub bank law health care life style \
    center global international travel hotel booking jobs career academy school \
    university science software computer systems agency consulting marketing \
    studio gallery photography film news wiki zip mov new old one xyz app \
    dev page site web online
    """

    private static let multi = """
    co.uk org.uk ac.uk gov.uk net.uk me.uk ltd.uk plc.uk sch.uk \
    com.au net.au org.au edu.au gov.au asn.au id.au \
    co.jp or.jp ne.jp ac.jp go.jp ad.jp gr.jp ed.jp lg.jp \
    com.br net.br org.br gov.br art.br blog.br \
    co.nz net.nz org.nz govt.nz ac.nz school.nz geek.nz gen.nz kiwi.nz maori.nz \
    co.za org.za web.za gov.za ac.za net.za law.za \
    co.in net.in org.in gen.in firm.in ind.in ac.in gov.in res.in ernet.in \
    com.mx org.mx gob.mx net.mx edu.mx \
    com.ar org.ar net.ar gob.ar \
    com.tr org.tr net.tr gov.tr av.tr dr.tr \
    com.tw org.tw net.tw gov.tw edu.tw idv.tw \
    com.cn net.cn org.cn gov.cn ac.cn edu.cn \
    co.kr or.kr go.kr ac.kr ne.kr re.kr pe.kr hs.kr ms.kr es.kr sc.kr kg.kr \
    com.hk org.hk net.hk edu.hk gov.hk idv.hk \
    com.sg org.sg net.sg edu.sg gov.sg per.sg \
    com.my org.my net.my gov.my edu.my \
    co.id or.id go.id ac.id sch.id web.id my.id biz.id \
    com.ph org.ph net.ph gov.ph \
    com.vn net.vn org.vn gov.vn ac.vn edu.vn health.vn info.vn name.vn pro.vn biz.vn \
    com.ua org.ua net.ua gov.ua in.ua co.ua pp.ua \
    co.il org.il ac.il gov.il muni.il net.il k12.il idf.il \
    com.eg edu.eg gov.eg org.eg \
    com.sa org.sa edu.sa gov.sa med.sa pub.sa net.sa \
    ae.org \
    co.th ac.th go.th in.th mi.th net.th or.th \
    co.ke or.ke ac.ke go.ke ne.ke sc.ke me.ke \
    com.ng org.ng gov.ng edu.ng net.ng \
    com.pk org.pk gov.pk net.pk edu.pk web.pk fam.pk \
    com.bd org.bd ac.bd gov.bd net.bd \
    com.np org.np gov.np edu.np \
    co.ug or.ug ac.ug go.ug sc.ug ne.ug \
    co.tz or.tz ac.tz go.tz sc.tz ne.tz hotel.tz mil.tz \
    com.pe org.pe net.pe gob.pe edu.pe mil.pe nom.pe \
    com.co org.co net.co gov.co edu.co mil.co nom.co \
    com.ve org.ve net.ve gov.ve edu.ve mil.ve web.ve co.ve \
    com.pl org.pl net.pl gov.pl edu.pl \
    co.at or.at ac.at gv.at priv.at \
    com.ru net.ru org.ru pp.ru spb.ru msk.ru \
    gov.uk police.uk
    """
}
